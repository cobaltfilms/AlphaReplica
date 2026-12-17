import Foundation

/// What AlphaReplica knows of the camera makers' tools: the latest version it was checked against,
/// where to get it, and what an installed version is known not to read. Shown in Settings › RAW tools,
/// with the vendor's download page even when the tool is installed (Paul, 2026-12-17).
///
/// Like the LTO firmware catalogue, it is AlphaReplica's own: built into the app and refreshed with
/// each release, no third-party service is asked. A local file (Application Support/AlphaReplica/
/// tools.json) wins over the built-in table, so a newer version can be noted without a release.
public struct ToolCatalog: Codable, Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        /// "art-cmd", "rawviewer", "redline", "braw-sdk".
        public var tool: String
        /// The latest version seen on the vendor's page; nil when not tracked.
        public var latest: String?
        public var downloadPage: String
        /// Said when the installed version is `limitUpTo` or older (e.g. a camera it cannot decode).
        public var limit: String?
        public var limitUpTo: String?
        public var checked: String

        public init(tool: String, latest: String?, downloadPage: String, limit: String? = nil, limitUpTo: String? = nil, checked: String) {
            self.tool = tool; self.latest = latest; self.downloadPage = downloadPage
            self.limit = limit; self.limitUpTo = limitUpTo; self.checked = checked
        }
    }
    public var updated: String
    public var entries: [Entry]

    public init(updated: String, entries: [Entry]) { self.updated = updated; self.entries = entries }

    /// Only versions read on the vendor's own page go in `latest`.
    public static let builtIn = ToolCatalog(updated: "2026-12-17", entries: [
        Entry(tool: "art-cmd", latest: "1.1.1", downloadPage: MediaTools.arri.downloadPage.absoluteString, checked: "2026-12-17"),
        // 6.0: on Sony's page 00408235 (Paul, 2026-12-17); 00380509 still offers 5.3.
        Entry(tool: "rawviewer", latest: "6.0", downloadPage: SonyRAWViewerProvider.downloadPage.absoluteString,
              limit: "RAW Viewer 5.3.0 (March 2026) and older predate the FX5 and cannot decode its X-OCN (no stills in the report).",
              limitUpTo: "5.3.0", checked: "2026-12-17"),
        Entry(tool: "redline", latest: nil, downloadPage: MediaTools.red.downloadPage.absoluteString, checked: "2026-12-17"),
        Entry(tool: "braw-sdk", latest: nil, downloadPage: MediaTools.brawSDKPage.absoluteString, checked: "2026-12-17"),
    ])

    public static func current(overrideURL: URL? = nil) -> ToolCatalog {
        let url = overrideURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/tools.json")
        if let d = try? Data(contentsOf: url), let c = try? JSONDecoder().decode(ToolCatalog.self, from: d) { return c }
        return builtIn
    }

    public func entry(_ tool: String) -> Entry? { entries.first { $0.tool == tool } }

    public enum Status: Equatable, Sendable {
        case upToDate
        case updateAvailable(latest: String)
        /// Installed is newer than the catalogue: the catalogue is behind, nothing to do.
        case newerThanCatalogue
        case notTracked
    }

    public func status(of tool: String, installed: String?) -> Status {
        guard let latest = entry(tool)?.latest, let installed else { return .notTracked }
        switch Self.compare(installed, latest) {
        case .orderedAscending: return .updateAvailable(latest: latest)
        case .orderedSame: return .upToDate
        case .orderedDescending: return .newerThanCatalogue
        }
    }

    /// The known limit of the installed version, if it applies.
    public func limit(of tool: String, installed: String?) -> String? {
        guard let e = entry(tool), let limit = e.limit else { return nil }
        guard let upTo = e.limitUpTo else { return limit }
        guard let installed else { return nil }
        return Self.compare(installed, upTo) != .orderedDescending ? limit : nil
    }

    /// Numeric, part by part: "5.3.0.03130" = "5.3.0", "1.10" > "1.9". Text after the numbers is ignored.
    public static func compare(_ a: String, _ b: String) -> ComparisonResult {
        func parts(_ s: String) -> [Int] {
            let head = s.prefix { $0.isNumber || $0 == "." }
            return head.split(separator: ".").map { Int($0) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        let n = min(3, max(x.count, y.count))   // build numbers past major.minor.patch do not count
        for i in 0..<n {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
