import Foundation

// Help › Report a Problem…: the report goes to the Alpha suite's feedback relay, which files it as a
// public issue on github.com/cobaltfilms/AlphaReplica through a GitHub App (AlphaShared,
// Services/feedback-worker). AlphaShared's FeedbackClient, rewritten here so AlphaReplica keeps no
// package dependency. No token or secret: the relay asks for none, and the reporter stays anonymous.

/// What the operator wrote, cut to what the relay publishes.
public struct FeedbackReport: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable { case bug, feature }

    /// The relay's limits (UTF-16 units, as JavaScript counts): longer text is cut there anyway.
    public static let summaryLimit = 200
    public static let detailsLimit = 8000

    public var kind: Kind
    public var summary: String
    public var details: String

    public init(kind: Kind = .bug, summary: String = "", details: String = "") {
        self.kind = kind; self.summary = summary; self.details = details
    }

    public var isEmpty: Bool { Self.oneLine(summary).isEmpty && details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The summary as published: one line, at most `summaryLimit`.
    public var sentSummary: String { Self.cut(Self.oneLine(summary), to: Self.summaryLimit) }
    public var summaryIsCut: Bool { Self.oneLine(summary).utf16.count > Self.summaryLimit }

    /// Room left for the operator's text once the diagnostics are appended.
    public static func detailsRoom(diagnostics: String) -> Int { detailsLimit - diagnostics.utf16.count - 2 }

    /// The details as published: the operator's text, cut to leave room for the diagnostics, then the diagnostics.
    public func sentDetails(diagnostics: String) -> String {
        let own = Self.cut(details.trimmingCharacters(in: .whitespacesAndNewlines), to: Self.detailsRoom(diagnostics: diagnostics))
        return own.isEmpty ? diagnostics : own + "\n\n" + diagnostics
    }
    public func detailsAreCut(diagnostics: String) -> Bool {
        details.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count > Self.detailsRoom(diagnostics: diagnostics)
    }

    /// The whole report as text, for the clipboard.
    public func plainText(diagnostics: String) -> String {
        let tag = kind == .feature ? "Feature" : "Bug"
        return "[\(tag)] \(sentSummary)\n\n" + sentDetails(diagnostics: diagnostics)
    }

    static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// At most `limit` UTF-16 units, never splitting a character (an emoji, an accented letter).
    static func cut(_ s: String, to limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard s.utf16.count > limit else { return s }
        var out = "", used = 0
        for ch in s {
            let n = ch.utf16.count
            if used + n > limit { break }
            out.append(ch); used += n
        }
        return out
    }
}

/// The relay's protocol: the request, and what its answer means.
public enum FeedbackRelay {
    public static let endpoint = URL(string: "https://feedback.cobaltfilms.be/api/feedback")!
    public static let product = "alphareplica"
    public static let repository = "cobaltfilms/AlphaReplica"
    public static let newIssuePage = URL(string: "https://github.com/\(repository)/issues/new")!

    /// Said in the window before anything is sent.
    public static let publicNotice = "Reports are published as public issues on GitHub, without file paths or e-mail addresses. The issue opens in your browser once the report is sent."

    /// All that is attached on its own: the app's version, macOS's and the processor. No log, no volume,
    /// card or project name, no path.
    public static func diagnostics(appVersion: String = currentAppVersion,
                                   system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                                   architecture: String = currentArchitecture) -> String {
        let mac = "\(system.majorVersion).\(system.minorVersion)" + (system.patchVersion > 0 ? ".\(system.patchVersion)" : "")
        return "AlphaReplica \(appVersion) · macOS \(mac) · \(architecture)"
    }

    public static var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    public static func request(for report: FeedbackReport, appVersion: String = currentAppVersion,
                               diagnostics: String) -> URLRequest {
        let payload: [String: String] = [
            "kind": report.kind.rawValue,
            "summary": report.sentSummary,
            "details": report.sentDetails(diagnostics: diagnostics),
            "app_version": appVersion,
            "product": product,
        ]
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        req.timeoutInterval = 20
        return req
    }

    public enum Outcome: Equatable, Sendable {
        /// Filed; `issue` is nil when the answer named no GitHub page to open.
        case filed(issue: URL?)
        case failed(Failure)
    }

    public enum Failure: Equatable, Sendable {
        case empty, tooLarge, tooMany, gitHubUnreachable, unreachable, other(status: Int)

        public var message: String {
            switch self {
            case .empty: return "The report is empty: write a summary or some details."
            case .tooLarge: return "The report is too large for the relay (32 KB at most)."
            case .tooMany: return "Too many reports from this network in the last minute. Wait a minute and try again."
            case .gitHubUnreachable: return "The relay could not reach GitHub. Try again later."
            case .unreachable: return "The feedback relay could not be reached. Check the connection and try again."
            case .other(let status): return "The relay answered with an error (HTTP \(status))."
            }
        }
    }

    /// What the relay's answer means. `status` nil: no answer at all.
    public static func outcome(status: Int?, data: Data?) -> Outcome {
        switch status {
        case 200: return .filed(issue: issueURL(in: data))
        case 422: return .failed(.empty)
        case 413: return .failed(.tooLarge)
        case 429: return .failed(.tooMany)
        case 502: return .failed(.gitHubUnreachable)
        case nil: return .failed(.unreachable)
        case let s?: return .failed(.other(status: s))
        }
    }

    /// The issue's page from the relay's answer, only if it is an https page on github.com: nothing else is
    /// ever opened from what the network says.
    public static func issueURL(in data: Data?) -> URL? {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["url"] as? String,
              let parts = URLComponents(string: text), let url = parts.url
        else { return nil }
        guard parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "github.com",
              parts.port == nil, parts.user == nil, parts.password == nil
        else { return nil }
        return url
    }

    /// GitHub's new-issue page, filled in, for when the relay fails. The body is cut so the address stays
    /// under what browsers and GitHub accept; `bodyIsCut` says so, and the window copies the whole report.
    public static func prefilledIssue(for report: FeedbackReport, diagnostics: String,
                                      maxBodyLength: Int = 6000) -> (url: URL, bodyIsCut: Bool) {
        let tag = report.kind == .feature ? "Feature" : "Bug"
        let body = report.sentDetails(diagnostics: diagnostics)
        let cut = FeedbackReport.cut(body, to: maxBodyLength)
        var parts = URLComponents(url: newIssuePage, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            URLQueryItem(name: "title", value: "[\(tag)] \(report.sentSummary)"),
            URLQueryItem(name: "body", value: cut),
            URLQueryItem(name: "labels", value: report.kind == .feature ? "enhancement" : "bug"),
        ]
        return (parts.url!, cut.utf16.count < body.utf16.count)
    }

    /// Sends a request and gives back the status and body; `nil` status when nothing answered.
    public typealias Transport = @Sendable (URLRequest) async -> (status: Int?, data: Data?)

    /// The real network, ephemeral (no cookie, no cache). Refuses to run under XCTest: every POST that
    /// reaches the relay opens a public issue.
    public static let network: Transport = { request in
        if NSClassFromString("XCTestCase") != nil { return (nil, nil) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request) else { return (nil, nil) }
        return ((response as? HTTPURLResponse)?.statusCode, data)
    }

    public static func send(_ report: FeedbackReport, appVersion: String = currentAppVersion, diagnostics: String,
                            transport: Transport = network) async -> Outcome {
        if report.isEmpty { return .failed(.empty) }
        let (status, data) = await transport(request(for: report, appVersion: appVersion, diagnostics: diagnostics))
        return outcome(status: status, data: data)
    }
}
