import Foundation
import CryptoKit
import ReplicaHash
import ReplicaEngine
import ReplicaMHL
import ReplicaKit
import ReplicaMedia

/// Everything a copy certificate states. Built from a finished job; written
/// as PDF (for people), CSV (for spreadsheets) and JSON (for Cockpit, MAMs, scripts).
public struct Certificate: Codable, Sendable {
    public struct Destination: Codable, Sendable {
        public var path: String
        public var state: String
        public var filesVerified: Int
        public var healed: [String]
        public var failures: [String]
        public var mhlFile: String?
        /// SHA-256 of the MHL generation file: pins the manifest this certificate vouches for.
        public var mhlSHA256: String?
    }
    public struct File: Codable, Sendable {
        public var path: String
        public var size: UInt64
        public var hashes: [String: String]
    }

    public var reportNumber: String
    public var jobID: String
    public var project: String
    public var shootDay: String
    public var card: String
    public var media: String
    public var format: String
    public var source: String
    public var operatorName: String
    public var host: String
    public var tool: String
    public var algorithms: [String]
    public var verification: String
    public var rereadSource: Bool
    public var started: Date
    public var finished: Date
    public var fileCount: Int
    public var byteCount: UInt64
    public var sealed: Bool
    public var destinations: [Destination]
    public var warnings: [String]
    public var files: [File]
    /// Picture report: one entry per clip, stills kept out of the JSON.
    public var clips: [ClipInfo] = []

    public var seconds: Double { max(finished.timeIntervalSince(started), 0.001) }
    public var throughput: Double { Double(byteCount) / seconds }

    public init(result: CopyResult, options: CopyOptions, project: ProjectInfo, card: String, info: CardInfo?,
                reportNumber: String, host: String = ProcessInfo.processInfo.hostName) {
        self.reportNumber = reportNumber
        jobID = result.jobID.uuidString
        self.project = project.name
        shootDay = project.shootDay
        self.card = card
        media = info?.media.rawValue ?? "DATA"
        format = info?.formatDescription ?? ""
        source = result.source.path
        operatorName = project.operatorName
        self.host = host
        tool = "AlphaReplica \(ReplicaVersion.string)"
        algorithms = options.algorithms.map(\.name)
        verification = options.verification == .readBack ? "Read-back of every destination" : "Size only"
        rereadSource = options.rereadSource
        started = result.started
        finished = result.finished
        fileCount = result.fileCount
        byteCount = result.byteCount
        sealed = result.isSealed
        warnings = result.warnings
        destinations = result.destinations.map { d in
            var sha: String?
            if let m = d.mhlURL, let data = try? Data(contentsOf: m) {
                sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            return Destination(path: d.url.path, state: d.state.rawValue, filesVerified: d.filesVerified, healed: d.healed,
                               failures: d.failures.map(\.description), mhlFile: d.mhlURL?.lastPathComponent, mhlSHA256: sha)
        }
        files = result.sourceHashes.keys.sorted().map { p in
            let h = result.sourceHashes[p] ?? [:]
            return File(path: p, size: 0, hashes: Dictionary(uniqueKeysWithValues: h.map { ($0.key.name, $0.value) }))
        }
        // Sizes come from the first destination's copy (identical by construction when verified).
        if let first = result.destinations.first?.url {
            for i in files.indices {
                files[i].size = (try? FileManager.default.attributesOfItem(atPath: first.appendingPathComponent(files[i].path).path)[.size] as? NSNumber)?.uint64Value
                    ?? (try? FileManager.default.attributesOfItem(atPath: result.source.appendingPathComponent(files[i].path).path)[.size] as? NSNumber)?.uint64Value ?? 0
            }
        }
    }

    // MARK: Output

    public struct Written: Sendable { public var pdf: URL?; public var csv: URL; public var json: URL }

    /// Write PDF + CSV + JSON as `<folder>/<card>_<report>.{pdf,csv,json}`.
    public func write(to folder: URL, pdf: Bool = true) throws -> Written {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = "\(FolderTemplateSafe.name(card))_\(reportNumber)"
        let json = folder.appendingPathComponent(base + ".json")
        let csv = folder.appendingPathComponent(base + ".csv")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: json, options: .atomic)
        try Data(csvText().utf8).write(to: csv, options: .atomic)
        var pdfURL: URL?
        if pdf {
            let u = folder.appendingPathComponent(base + ".pdf")
            try CertificatePDF.render(self, to: u)
            pdfURL = u
        }
        return Written(pdf: pdfURL, csv: csv, json: json)
    }

    public func csvText() -> String {
        let q = TextSafety.csvCell
        var header = ["path", "size"] + algorithms.map(q)
        header += destinations.indices.map { "destination_\($0 + 1)" }
        var lines = [header.joined(separator: ",")]
        for f in files {
            var row = [q(f.path), String(f.size)] + algorithms.map { q(f.hashes[$0] ?? "") }
            for d in destinations {
                let failed = d.failures.contains { $0.hasPrefix(f.path + ":") }
                row.append(failed ? "failed" : d.state == "sealed" ? "verified" : d.state)
            }
            lines.append(row.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

enum FolderTemplateSafe {
    static func name(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let out = String(s.unicodeScalars.map { bad.contains($0) ? "-" : Character($0) })
        return out.isEmpty ? "card" : out
    }
}
