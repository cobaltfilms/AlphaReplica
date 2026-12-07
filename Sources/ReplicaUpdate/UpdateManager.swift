// Ported from AlphaShared 1.6.2 (Sources/AlphaSub/UI/Updater.swift, UpdateManager) with AlphaNote's
// install-location check and AlphaSUB's release-notes browser (every version's notes from GitHub); AlphaSUB's
// Secure Mode and crash detector are left out. Replaced by the AlphaShared package once that is public.
import Foundation
import AppKit

/// The release stream the app follows.
public enum UpdateChannel: String, CaseIterable, Identifiable, Codable, Sendable {
    case stable, beta
    public var id: String { rawValue }
    public var label: String { self == .stable ? "Stable" : "Beta" }
}

/// One appcast: the latest build of a channel (AlphaShared's format, field for field).
public struct UpdateInfo: Decodable, Equatable, Sendable {
    public let version: String
    public let build: String?
    public let notes: String?
    /// The zip of AlphaReplica.app, under the feed's `downloadPrefix`.
    public let url: String
    public let minimumSystemVersion: String?

    public init(version: String, build: String? = nil, notes: String? = nil, url: String, minimumSystemVersion: String? = nil) {
        self.version = version; self.build = build; self.notes = notes; self.url = url; self.minimumSystemVersion = minimumSystemVersion
    }
}

// MARK: - Anonymous sessions and the redirect rule

/// Every request the updater makes is anonymous: no credential store and no cookies. The feed is
/// public; there is nothing to authenticate.
private func anonymousConfiguration() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.urlCredentialStorage = nil
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.timeoutIntervalForRequest = 30
    return config
}

/// Follows a redirect only where the feed allows (HTTPS, GitHub's hosts). GitHub answers a release
/// download with a redirect to its asset host; a redirect anywhere else is not followed.
private final class FeedRedirectPolicy: NSObject, URLSessionTaskDelegate {
    let feed: UpdateFeed
    init(feed: UpdateFeed) { self.feed = feed }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if feed.allowsRedirect(to: request.url) { completionHandler(request) }
        else {
            NSLog("Updater: not following a redirect to %@", request.url?.absoluteString ?? "<none>")
            completionHandler(nil)
        }
    }
}

/// One-shot download that streams to disk and reports a 0…1 fraction. Redirects follow the same rule.
private final class ProgressDownloader: NSObject, URLSessionDownloadDelegate {
    private let onProgress: (Double) -> Void
    private let feed: UpdateFeed
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var session: URLSession!
    private(set) var refusedRedirect: URL?

    init(feed: UpdateFeed, onProgress: @escaping (Double) -> Void) {
        self.feed = feed
        self.onProgress = onProgress
        super.init()
        session = URLSession(configuration: anonymousConfiguration(), delegate: self, delegateQueue: nil)
    }

    func download(_ request: URLRequest) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            session.downloadTask(with: request).resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if feed.allowsRedirect(to: request.url) { completionHandler(request) }
        else {
            NSLog("Updater: not following a download redirect to %@", request.url?.absoluteString ?? "<none>")
            refusedRedirect = request.url
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The system deletes `location` as soon as this returns: move it now.
        let response = downloadTask.response ?? URLResponse()
        let stable = FileManager.default.temporaryDirectory.appendingPathComponent("AlphaReplicaUpdate-\(UUID().uuidString).zip")
        do {
            try FileManager.default.moveItem(at: location, to: stable)
            continuation?.resume(returning: (stable, response))
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        continuation?.resume(throwing: error)
        continuation = nil
        session.finishTasksAndInvalidate()
    }
}

// MARK: - Update manager

/// Checks the feed, offers a newer build, and installs it only if it is AlphaReplica, signed by the
/// same team with a notarized Developer ID certificate, and the version that was offered. Never while
/// `installBlocker` says copies are running: replacing the app stops them.
@MainActor
public final class UpdateManager: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateInfo)
        case downloading(Double)
        case installing
        /// The release page was opened: this build cannot install the update itself (why).
        case manualInstall(URL, reason: String)
        case failed(String)
    }

    public let feed: UpdateFeed
    public let currentVersion: String
    /// The channel to follow (the app's setting).
    public var channel: UpdateChannel = .stable
    /// Why installing now would hurt (copies or uploads running), or nil.
    public var installBlocker: () -> String? = { nil }

    @Published public var phase: Phase = .idle {
        didSet { if case .available = phase {} else { offeredNotes = nil } }
    }
    @Published public var showingSheet = false
    @Published public private(set) var lastChecked: Date?
    /// Help › Release Notes… and the update window's "All release notes…": every version's notes.
    @Published public var showingReleaseNotes = false
    /// What the update window shows of an offer: the notes of every version since the running one
    /// (`ReleaseNotesCatalog.since`). Nil while GitHub is asked; the window shows the appcast's meanwhile.
    @Published public var offeredNotes: ReleaseNotesLoad?

    /// Where the notes of every release are read (the feed's GitHub releases API); tests point it at a file.
    var releasesAPI: URL?

    private let session: URLSession
    private var offerIsAcrossChannels = false
    /// Where the last check's date is kept (nil: nowhere, as in tests).
    private let defaults: UserDefaults?
    private static let lastCheckedKey = "be.cobaltfilms.alphareplica.lastUpdateCheck"

    public init(feed: UpdateFeed = .alphaReplica, currentVersion: String? = nil, defaults: UserDefaults? = .standard) {
        self.feed = feed
        self.currentVersion = currentVersion ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0")
        self.defaults = defaults
        session = URLSession(configuration: anonymousConfiguration(), delegate: FeedRedirectPolicy(feed: feed), delegateQueue: nil)
        releasesAPI = feed.releasesAPI
        lastChecked = defaults?.object(forKey: Self.lastCheckedKey) as? Date
    }

    deinit { session.finishTasksAndInvalidate() }

    // MARK: Check

    /// The automatic check: at most once per `interval`, silent unless an update is there.
    public func checkIfDue(every interval: TimeInterval = 6 * 3600) {
        if case .checking = phase { return }
        if case .downloading = phase { return }
        if case .installing = phase { return }
        if let last = lastChecked, Date().timeIntervalSince(last) < interval { return }
        check(userInitiated: false)
    }

    public func check(userInitiated: Bool, crossChannel: Bool = false) {
        phase = .checking
        if userInitiated { showingSheet = true }
        Task {
            do {
                let info = try await fetchAppcast(feed.appcast(for: channel))
                markChecked()
                if let min = info.minimumSystemVersion, !Self.systemIsAtLeast(min) {
                    phase = userInitiated ? .failed("AlphaReplica \(info.version) needs macOS \(min) or later.") : .upToDate
                    return
                }
                if VersionComparator.shouldOfferUpdate(candidate: info.version, current: currentVersion, crossChannel: crossChannel) {
                    offerIsAcrossChannels = crossChannel
                    phase = .available(info)
                    showingSheet = true
                    loadOfferedNotes(info)
                } else {
                    phase = .upToDate
                }
            } catch UpdateError.notPublished {
                markChecked()
                phase = userInitiated ? .failed("No release of AlphaReplica has been published on this channel yet.") : .idle
            } catch {
                phase = userInitiated ? .failed("Couldn't check for updates: \(error.localizedDescription)") : .idle
            }
        }
    }

    /// Follow another channel, and check it at once (it may offer a build that is not newer).
    public func switchChannel(to c: UpdateChannel) {
        channel = c
        check(userInitiated: true, crossChannel: true)
    }

    private func markChecked() {
        lastChecked = Date()
        defaults?.set(lastChecked, forKey: Self.lastCheckedKey)
    }

    /// A plain GET: no cookie, no credential, nothing about the user or this Mac — only a generic
    /// User-Agent naming the product and version (instead of the system's, which names the OS build).
    func plainRequest(_ url: URL, timeout: TimeInterval = 30) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue("\(feed.product)/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return req
    }

    private func fetchAppcast(_ url: URL) async throws -> UpdateInfo {
        let (data, response) = try await session.data(for: plainRequest(url))
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 { throw UpdateError.notPublished }
            if http.statusCode != 200 { throw UpdateError.message("The update feed answered HTTP \(http.statusCode).") }
        }
        return try JSONDecoder().decode(UpdateInfo.self, from: data)
    }

    // MARK: Release notes

    /// The product's releases from GitHub's releases API, newest first (drafts and other products'
    /// releases left out), or nil when it could not be read: offline, rate-limited, not a list.
    func fetchReleases() async -> [UpdateFeed.Release]? {
        guard let api = releasesAPI else { return nil }
        do {
            var req = plainRequest(api, timeout: 15)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw UpdateError.message("The releases API answered HTTP \(http.statusCode).")
            }
            return try feed.ownReleases(fromReleasesJSON: data)
        } catch {
            NSLog("Updater: release notes not read: %@", error.localizedDescription)
            return nil
        }
    }

    /// Every published version's notes, newest first (Help › Release Notes…): GitHub's releases, betas
    /// only on the beta channel, and what the appcasts offer that GitHub does not list yet. When GitHub
    /// cannot be reached, the appcasts' notes alone.
    public func fetchAllReleaseNotes() async -> ReleaseNotesLoad {
        let releases = await fetchReleases()
        var appcasts: [(info: UpdateInfo, beta: Bool)] = []
        for (url, beta) in [(feed.stableAppcast, false), (feed.betaAppcast, true)] where !beta || channel == .beta {
            if let info = try? await fetchAppcast(url) { appcasts.append((info, beta)) }
        }
        let notes = ReleaseNotesCatalog.all(releases: releases ?? [], appcasts: appcasts, product: feed.product,
                                            includeBetas: channel == .beta, running: currentVersion)
        return ReleaseNotesLoad(notes: notes, fromGitHub: releases != nil)
    }

    /// The notes of every version from the running one up to `info`, for the update window.
    public func notesSinceRunning(upTo info: UpdateInfo) async -> ReleaseNotesLoad {
        let releases = await fetchReleases()
        let all = ReleaseNotesCatalog.all(releases: releases ?? [], appcasts: [], product: feed.product,
                                          includeBetas: channel == .beta, running: currentVersion)
        return ReleaseNotesLoad(notes: ReleaseNotesCatalog.since(running: currentVersion, offered: info, from: all,
                                                                 includeBetas: channel == .beta, product: feed.product),
                                fromGitHub: releases != nil)
    }

    private func loadOfferedNotes(_ info: UpdateInfo) {
        offeredNotes = nil
        Task {
            let load = await notesSinceRunning(upTo: info)
            // Only for the offer still on screen.
            if case .available(let now) = phase, now == info { offeredNotes = load }
        }
    }

    static func systemIsAtLeast(_ version: String) -> Bool {
        let p = version.split(separator: ".").compactMap { Int($0) }
        guard !p.isEmpty else { return true }
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: p[0], minorVersion: p.count > 1 ? p[1] : 0, patchVersion: p.count > 2 ? p[2] : 0))
    }

    // MARK: Install

    /// Why this build has to be installed by hand (not Developer ID signed, or not replaceable where
    /// it runs), or nil when it can replace itself.
    public var manualInstallReason: String? {
        if UpdateSignatureVerifier.runningTeamIdentifier() == nil || Bundle.main.bundleIdentifier == nil {
            return "This copy of AlphaReplica is not signed with a Developer ID, so it cannot verify or install an update itself. Download the zip from the release page and replace AlphaReplica in Applications; Developer ID builds then update themselves, after checking the update's signature."
        }
        return UpdateInstallLocation.problem(bundlePath: Bundle.main.bundlePath)?.message
    }

    public func downloadAndInstall(_ info: UpdateInfo) {
        if let busy = installBlocker() { phase = .failed(busy); return }
        guard let url = URL(string: info.url) else { phase = .failed("The update URL is invalid."); return }
        // Only from where AlphaReplica's releases are published: whoever can change the appcast cannot
        // point it anywhere else, and even from there nothing is installed that fails the checks below.
        guard feed.allowsDownload(url) else {
            NSLog("Updater: refusing a download outside %@: %@", feed.downloadPrefix.absoluteString, info.url)
            phase = .failed("The update is not hosted where AlphaReplica's releases are published, and was not downloaded.")
            return
        }
        if let reason = manualInstallReason { openReleasePage(for: url, reason: reason); return }
        guard let team = UpdateSignatureVerifier.runningTeamIdentifier(), let bundleID = Bundle.main.bundleIdentifier else { return }
        phase = .downloading(0)
        let running = currentVersion
        let acrossChannels = offerIsAcrossChannels
        Task {
            do {
                let zipURL = try await download(from: url)
                phase = .installing
                let appURL = try unzipApp(at: zipURL)
                try? FileManager.default.removeItem(at: zipURL)
                try verifySignature(of: appURL, bundleIdentifier: bundleID, team: team)
                try verifyVersion(of: appURL, offered: info.version, running: running, acrossChannels: acrossChannels)
                // Last checks before quitting: never quit when the app cannot come back, nor while copies run.
                if let problem = UpdateInstallLocation.problem(bundlePath: Bundle.main.bundlePath) {
                    try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent())
                    openReleasePage(for: url, reason: problem.message)
                    return
                }
                if let busy = installBlocker() {
                    try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent())
                    phase = .failed(busy)
                    return
                }
                let requirement = try UpdateSignatureVerifier.requirement(bundleIdentifier: bundleID, teamIdentifier: team)
                try relaunch(replacingWith: appURL, requirement: requirement)
            } catch {
                phase = .failed("Update failed: \(error.localizedDescription)")
            }
        }
    }

    private func openReleasePage(for url: URL, reason: String) {
        let page = UpdateReleasePage.url(forDownload: url, fallback: feed.releasesPage)
        NSWorkspace.shared.open(page)
        phase = .manualInstall(page, reason: reason)
    }

    private func verifySignature(of appURL: URL, bundleIdentifier: String, team: String) throws {
        do {
            try UpdateSignatureVerifier.verify(appAt: appURL, bundleIdentifier: bundleIdentifier, teamIdentifier: team)
        } catch {
            NSLog("Updater: refusing to install — signature check failed: %@", error.localizedDescription)
            try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent())
            throw UpdateError.message("The downloaded update is not signed by AlphaReplica's developer and was not installed.")
        }
    }

    private func verifyVersion(of appURL: URL, offered: String, running: String, acrossChannels: Bool) throws {
        do {
            try UpdateVersionGate.check(bundleVersion: UpdateVersionGate.version(ofAppAt: appURL), offered: offered,
                                        running: running, acrossChannels: acrossChannels)
        } catch {
            NSLog("Updater: refusing to install — %@", error.localizedDescription)
            try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent())
            throw UpdateError.message("The downloaded update is not the version that was offered and was not installed.")
        }
    }

    private func download(from url: URL) async throws -> URL {
        let downloader = ProgressDownloader(feed: feed) { [weak self] fraction in
            Task { @MainActor in
                guard let self, case .downloading = self.phase else { return }
                self.phase = .downloading(fraction)
            }
        }
        let (dest, response) = try await downloader.download(plainRequest(url))
        if let refused = downloader.refusedRedirect {
            try? FileManager.default.removeItem(at: dest)
            throw UpdateError.message("The download was redirected to an unexpected address (\(refused.host ?? refused.absoluteString)) and was stopped. The update can be downloaded by hand from the release page.")
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            try? FileManager.default.removeItem(at: dest)
            throw UpdateError.message("The release server answered HTTP \(http.statusCode) for the update. The release may have been removed or the appcast is wrong.")
        }
        // An error page is not a zip: a real one starts with "PK".
        var head = Data()
        if let h = try? FileHandle(forReadingFrom: dest) { head = (try? h.read(upToCount: 4)) ?? Data(); try? h.close() }
        guard head.prefix(2) == Data([0x50, 0x4B]) else {
            try? FileManager.default.removeItem(at: dest)
            throw UpdateError.message("The download was not an update package; the server may have returned an error page. Try again later.")
        }
        return dest
    }

    /// Unzip with `ditto`, then find the bundle that is this app (`UpdateBundleSelector`).
    private func unzipApp(at zipURL: URL) throws -> URL {
        let fm = FileManager.default
        let outDir = fm.temporaryDirectory.appendingPathComponent("AlphaReplicaUpdate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zipURL.path, outDir.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw UpdateError.message("Could not unpack the downloaded update.") }
        guard let items = try? fm.contentsOfDirectory(at: outDir, includingPropertiesForKeys: nil) else {
            throw UpdateError.message("Could not read the unpacked update.")
        }
        var urls = items.filter { $0.pathExtension == "app" }
        for sub in items where (try? sub.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && sub.pathExtension != "app" {
            urls += (try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil))?.filter { $0.pathExtension == "app" } ?? []
        }
        let expectedName = Bundle.main.bundleURL.lastPathComponent
        let candidates = urls.map { UpdateBundleSelector.Candidate(name: $0.lastPathComponent, bundleIdentifier: Bundle(url: $0)?.bundleIdentifier) }
        switch UpdateBundleSelector.select(from: candidates, expectedName: expectedName, runningIdentifier: Bundle.main.bundleIdentifier) {
        case .success(let i): return urls[i]
        case .failure(.noBundleFound): throw UpdateError.message("The update didn't contain \(expectedName).")
        case .failure: throw UpdateError.message("The downloaded update is for a different application and was not installed.")
        }
    }

    /// Hand over to the detached helper (it waits for this process, swaps the bundle, checks the copy,
    /// relaunches), then quit at once.
    private func relaunch(replacingWith newApp: URL, requirement: String) throws {
        let (script, log) = try UpdateHelperScript.prepare(in: FileManager.default.temporaryDirectory)
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/bash")
        launcher.arguments = UpdateHelperScript.launchArguments(script: script, pid: ProcessInfo.processInfo.processIdentifier,
                                                                installed: Bundle.main.bundleURL, replacement: newApp,
                                                                log: log, requirement: requirement)
        try launcher.run()
        Thread.sleep(forTimeInterval: 0.5)
        exit(0)
    }

    enum UpdateError: LocalizedError {
        case message(String)
        case notPublished
        var errorDescription: String? {
            switch self {
            case .message(let m): return m
            case .notPublished: return "No release has been published yet."
            }
        }
    }
}
