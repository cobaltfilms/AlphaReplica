// Taken from AlphaShared 1.6.2 (Sources/AlphaSub/Core/UpdateFeed.swift), the suite's reviewed updater (security review
// 2026-12-01). Kept in step with it; replaced by the AlphaShared package once that is public.
import Foundation

/// Where an app built on this package looks for its updates, and the only
/// place it will download one from.
///
/// The feed is public and read anonymously: two JSON appcasts (stable, beta),
/// the release notes of a GitHub repository, and release zips under that
/// repository's `releases/download/`. No request the updater makes carries a
/// credential, and none needs one: a download is installed only if it is this
/// app, signed by this app's team, notarized and strictly newer
/// (`UpdateSignatureVerifier`, `UpdateVersionGate`).
///
/// Until AlphaShared 1.6.1 the feed was a private Gitea repository read with a
/// token compiled into every release. Releases are public binaries and the
/// suite is open source, so the token was not a secret; it is revoked, and
/// builds that still read Gitea with it see no further update.
///
/// AlphaReplica's is `UpdateFeed.alphaReplica`.
public struct UpdateFeed: Equatable, Sendable {
    /// The product's name, for logs. What the user reads comes from the bundle.
    public var product: String
    /// The stable channel's appcast.
    public var stableAppcast: URL
    /// The beta channel's appcast.
    public var betaAppcast: URL
    /// GitHub `owner/name` whose releases carry the notes shown in "All
    /// Release Notes", or nil to show the appcasts' notes only.
    public var releaseNotesRepository: String?
    /// Tags of this product's releases in that repository: a prefix followed
    /// directly by the version (`"v"` → `v1.8.2`, `"alphadcp-v"` →
    /// `alphadcp-v1.6.1`). Other releases in the repository — another
    /// product's, `vendor-asdcplib-…`, `dictionaries-v1` — are not its notes.
    public var releaseTagPrefixes: [String]
    /// The only place an update may be downloaded from. An appcast naming any
    /// other URL is refused before a byte is fetched.
    public var downloadPrefix: URL
    /// Hosts a feed or download request may be redirected to (each also
    /// covers its subdomains), always over HTTPS. GitHub serves release assets
    /// from its own asset hosts behind a redirect.
    public var redirectHosts: [String]

    public init(product: String,
                stableAppcast: URL,
                betaAppcast: URL,
                releaseNotesRepository: String?,
                releaseTagPrefixes: [String],
                downloadPrefix: URL,
                redirectHosts: [String] = UpdateFeed.gitHubHosts) {
        self.product = product
        self.stableAppcast = stableAppcast
        self.betaAppcast = betaAppcast
        self.releaseNotesRepository = releaseNotesRepository
        self.releaseTagPrefixes = releaseTagPrefixes
        self.downloadPrefix = downloadPrefix
        self.redirectHosts = redirectHosts
    }

    /// GitHub's web, API and asset hosts (`api.github.com`,
    /// `raw.githubusercontent.com`, `release-assets.githubusercontent.com`, …).
    public static let gitHubHosts = ["github.com", "githubusercontent.com"]

    /// A feed published on GitHub: the appcasts at the root of `branch` in
    /// `repository`, served by raw.githubusercontent.com; the notes of that
    /// repository's releases; downloads from its release assets.
    ///
    /// The arguments are constants written in an app's source, so a malformed
    /// one is a programming error and stops the app at launch rather than
    /// leaving it silently without updates.
    public static func gitHub(product: String,
                              repository: String,
                              branch: String = "main",
                              stableAppcast: String = "appcast.json",
                              betaAppcast: String = "appcast-beta.json",
                              releaseTagPrefixes: [String] = ["v"]) -> UpdateFeed {
        guard isRepository(repository),
              [branch, stableAppcast, betaAppcast].allSatisfy(isPathSegment),
              let stable = URL(string: "https://raw.githubusercontent.com/\(repository)/\(branch)/\(stableAppcast)"),
              let beta = URL(string: "https://raw.githubusercontent.com/\(repository)/\(branch)/\(betaAppcast)"),
              let downloads = URL(string: "https://github.com/\(repository)/releases/download/")
        else {
            preconditionFailure("UpdateFeed.gitHub: '\(repository)' '\(branch)' '\(stableAppcast)' '\(betaAppcast)' is not a usable feed")
        }
        return UpdateFeed(product: product, stableAppcast: stable, betaAppcast: beta,
                          releaseNotesRepository: repository,
                          releaseTagPrefixes: releaseTagPrefixes,
                          downloadPrefix: downloads)
    }

    /// AlphaReplica: `appcast.json` / `appcast-beta.json` at the root of its public repository,
    /// tags `v0.2.0`, zips under its releases.
    public static let alphaReplica = gitHub(product: "AlphaReplica", repository: "cobaltfilms/AlphaReplica")

    /// The appcast a channel follows.
    public func appcast(for channel: UpdateChannel) -> URL {
        channel == .beta ? betaAppcast : stableAppcast
    }

    /// The releases API of the release-notes repository (unauthenticated,
    /// newest first; 100 is GitHub's largest page).
    public var releasesAPI: URL? {
        guard let repository = releaseNotesRepository, Self.isRepository(repository) else { return nil }
        return URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=100")
    }

    /// The page listing every release, for someone who downloads by hand:
    /// the download prefix without its `download/`.
    public var releasesPage: URL {
        let path = downloadPrefix.path          // without its trailing slash
        guard path.hasSuffix("/releases/download"),
              var components = URLComponents(url: downloadPrefix, resolvingAgainstBaseURL: false)
        else { return downloadPrefix }
        components.path = String(path.dropLast("/download".count))
        return components.url ?? downloadPrefix
    }

    // MARK: Release tags

    /// The version a release tag names, if the release is this product's:
    /// one of `releaseTagPrefixes` (any case) directly followed by a digit.
    public func version(ofReleaseTag tag: String) -> String? {
        let lowered = tag.lowercased()
        for prefix in releaseTagPrefixes where !prefix.isEmpty {
            guard lowered.hasPrefix(prefix.lowercased()) else { continue }
            let version = String(tag.dropFirst(prefix.count))
            if let first = version.first, first.isASCII, first.isNumber { return version }
        }
        return nil
    }

    /// One release from the releases API that belongs to this product.
    public struct Release: Equatable, Sendable {
        public let tag: String
        public let version: String
        public let title: String
        public let notes: String
        /// `yyyy-MM-dd`, or empty.
        public let date: String
        public let prerelease: Bool
    }

    /// This product's published releases in a releases-API answer (GitHub's
    /// and Gitea's share this shape), in the order given. Drafts and other
    /// products' releases are left out.
    public func ownReleases(fromReleasesJSON data: Data) throws -> [Release] {
        try JSONDecoder().decode([PublishedRelease].self, from: data).compactMap { r in
            guard !(r.draft ?? false), let version = version(ofReleaseTag: r.tag_name) else { return nil }
            let title = (r.name?.isEmpty == false ? r.name : nil) ?? r.tag_name
            return Release(tag: r.tag_name, version: version, title: title,
                           notes: (r.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                           date: String((r.published_at ?? "").prefix(10)),
                           prerelease: r.prerelease ?? false)
        }
    }

    private struct PublishedRelease: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let published_at: String?
        let draft: Bool?
        let prerelease: Bool?
    }

    // MARK: Where requests may go

    /// May an update be downloaded from `url`? Only from under
    /// `downloadPrefix`: same scheme (HTTPS), host and port, no user or
    /// password, no query or fragment, and a path that continues the prefix's
    /// path without a `.`/`..` segment or an encoded separator that could
    /// step out of it.
    public func allowsDownload(_ url: URL?) -> Bool {
        guard let url, Self.isPlainHTTPS(url), Self.isPlainHTTPS(downloadPrefix),
              url.host?.lowercased() == downloadPrefix.host?.lowercased(),
              (url.port ?? 443) == (downloadPrefix.port ?? 443),
              url.query == nil, url.fragment == nil,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let prefixPath = URLComponents(url: downloadPrefix, resolvingAgainstBaseURL: false)?.percentEncodedPath
        else { return false }
        let lowered = path.lowercased()
        guard !lowered.contains("%2f"), !lowered.contains("%5c"), !lowered.contains("%2e"),
              !path.contains("\\")
        else { return false }

        var prefix = Self.segments(ofPath: prefixPath)
        if prefix.last == "" { prefix.removeLast() }
        let candidate = Self.segments(ofPath: path)
        guard candidate.count > prefix.count,
              zip(prefix, candidate).allSatisfy({ $0.caseInsensitiveCompare($1) == .orderedSame })
        else { return false }
        return candidate.dropFirst(prefix.count).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// May a feed or download request follow a redirect to `url`? Over HTTPS
    /// with no user or password, to one of `redirectHosts` or a subdomain of
    /// one. A redirect anywhere else is not followed.
    public func allowsRedirect(to url: URL?) -> Bool {
        guard let url, Self.isPlainHTTPS(url), url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), !host.isEmpty
        else { return false }
        return redirectHosts.contains { allowed in
            let allowed = allowed.lowercased()
            return !allowed.isEmpty && (host == allowed || host.hasSuffix("." + allowed))
        }
    }

    // MARK: Helpers

    private static func isPlainHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil
            && !(url.host ?? "").isEmpty
    }

    /// A path's segments after its leading slash; empty ones are kept, so
    /// `a//b` and a trailing slash stay visible.
    private static func segments(ofPath path: String) -> [String] {
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.first == "" { parts.removeFirst() }
        return parts
    }

    private static let nameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    private static func isPathSegment(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && s.unicodeScalars.allSatisfy(nameCharacters.contains)
    }

    /// `owner/name`, each a plain path segment.
    private static func isRepository(_ s: String) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 2 && parts.allSatisfy(isPathSegment)
    }
}
