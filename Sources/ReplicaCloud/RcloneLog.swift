import Foundation

/// One line rclone logged with `--use-json-log`, or a plain line it printed (fatal errors, usage).
public struct RcloneLogLine: Sendable, Equatable {
    public enum Level: String, Sendable { case debug, info, notice, warning, error, critical, raw }
    public var level: Level
    public var message: String
    /// The file the line is about, relative to the command's root ("Copied (new)", errors).
    public var object: String?
    public var size: Int64?
    public var stats: RcloneStats?

    public init(level: Level, message: String, object: String? = nil, size: Int64? = nil, stats: RcloneStats? = nil) {
        self.level = level; self.message = message; self.object = object; self.size = size; self.stats = stats
    }

    static func parse(_ line: String) -> RcloneLogLine {
        guard line.first == "{", let data = line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // "2026/12/02 00:27:45 CRITICAL: Failed to load config file …"
            var level = Level.raw
            for (word, l) in [("CRITICAL", Level.critical), ("ERROR", .error), ("NOTICE", .notice), ("INFO", .info), ("DEBUG", .debug)]
            where line.contains(" \(word) :") || line.contains(" \(word):") { level = l; break }
            return RcloneLogLine(level: level, message: line.trimmingCharacters(in: .whitespaces))
        }
        let level = Level(rawValue: (o["level"] as? String ?? "").lowercased()) ?? .raw
        let msg = (o["msg"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let stats = (o["stats"] as? [String: Any]).map(RcloneStats.init(json:))
        return RcloneLogLine(level: level, message: msg, object: o["object"] as? String,
                             size: (o["size"] as? NSNumber)?.int64Value, stats: stats)
    }

    /// "Copied (new)", "Copied (replaced existing)", "Copied (server-side copy)": the object arrived.
    public var isCopied: Bool { level == .info && message.hasPrefix("Copied") && object != nil }
}

/// rclone's running totals (`--stats`), as JSON.
public struct RcloneStats: Sendable, Equatable {
    public struct Transfer: Sendable, Equatable {
        public var name: String
        public var bytes: Int64
        public var size: Int64
        public var speed: Double
    }
    public var bytes: Int64
    public var totalBytes: Int64
    /// Bytes per second, as rclone averages it.
    public var speed: Double
    public var eta: Double?
    public var errors: Int
    public var transfers: Int
    public var totalTransfers: Int
    public var checks: Int
    public var transferring: [Transfer]

    init(json o: [String: Any]) {
        func i(_ k: String) -> Int64 { (o[k] as? NSNumber)?.int64Value ?? 0 }
        bytes = i("bytes"); totalBytes = i("totalBytes")
        speed = (o["speed"] as? NSNumber)?.doubleValue ?? 0
        eta = (o["eta"] as? NSNumber)?.doubleValue
        errors = Int(i("errors")); transfers = Int(i("transfers")); totalTransfers = Int(i("totalTransfers")); checks = Int(i("checks"))
        transferring = (o["transferring"] as? [[String: Any]] ?? []).map { t in
            Transfer(name: t["name"] as? String ?? "", bytes: (t["bytes"] as? NSNumber)?.int64Value ?? 0,
                     size: (t["size"] as? NSNumber)?.int64Value ?? 0, speed: (t["speed"] as? NSNumber)?.doubleValue ?? 0)
        }
    }
}

/// `rclone hashsum` prints "<hash>  <path>" per file; a file it could not hash is missing from
/// the output (or, with some backends, has an empty or "UNSUPPORTED" hash).
enum HashsumOutput {
    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let r = line.range(of: "  ") else { continue }
            let hash = line[line.startIndex..<r.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
            let path = String(line[r.upperBound...])
            if hash.isEmpty || hash == "unsupported" || hash.allSatisfy({ $0 == "-" }) { continue }
            out[path] = hash
        }
        return out
    }
}
