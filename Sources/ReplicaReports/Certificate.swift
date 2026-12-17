import Foundation
import CryptoKit
import ReplicaHash
import ReplicaEngine
import ReplicaMHL
import ReplicaKit
import ReplicaMedia
import ReplicaCloud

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
        /// HDE offload: the card's ARRIRAW clip this HDE clip was encoded from.
        public var encodedFrom: String?
        /// HDE offload: the size of that ARRIRAW clip, before compression (`size` is the HDE's).
        public var sourceSize: UInt64?
        /// What the reports show: the size on the card (before compression), else the file's.
        public var shownSize: UInt64 { sourceSize ?? size }
    }
    /// HDE offload: the card's ARRIRAW clips were encoded to HDE on the way to the destinations.
    public struct Transcode: Codable, Sendable {
        /// "arrirawhde 1.6.4.47".
        public var transcoder: String
        public var clips: Int
        /// What the card held; `byteCount` is what each destination holds.
        public var sourceBytes: UInt64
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
    /// How the card behaved while it was read (nil in certificates written before 0.2.3, and for clouds).
    public var sourceHealth: SourceHealth?
    public var files: [File]
    /// Picture report: one entry per clip, stills kept out of the JSON.
    public var clips: [ClipInfo] = []
    /// A cloud copy: what was sent, at what rate. Nil for drives, shares and tape.
    public var upload: Upload?
    /// HDE offload: what was encoded, and with what. Nil for every other copy.
    public var transcode: Transcode?

    public struct Upload: Codable, Sendable {
        public var files: Int
        public var bytes: UInt64
        /// The checksum compared: "xxh128" for a read-back, the provider's ("md5", "quickxor") otherwise.
        public var checkedWith: String
        public var readBack: Bool
    }

    /// Every destination matched the provider's own checksum (cloud, no download): verified, not sealed.
    public var providerVerified: Bool { !destinations.isEmpty && destinations.allSatisfy { $0.state == "verified" } }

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
        source = result.sourceDescription
        operatorName = project.operatorName
        self.host = host
        tool = "AlphaReplica \(ReplicaVersion.string)"
        algorithms = options.algorithms.map(\.name)
        verification = options.verification == .readBack ? "Read-back of every destination" : "Size only"
        // What was done, not what was asked: an HDE offload does not re-read the card, and a copy that
        // found the card unreliable re-reads it unasked (Paul, 2026-12-17: an HDE report said
        // "source re-read" when nothing was read again).
        rereadSource = result.sourceHealth.fullyReread
        started = result.started
        finished = result.finished
        fileCount = result.fileCount
        byteCount = result.byteCount
        sealed = result.isSealed
        warnings = result.warnings
        sourceHealth = result.sourceHealth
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
            return File(path: p, size: 0, hashes: Dictionary(uniqueKeysWithValues: h.map { ($0.key.name, $0.value) }), encodedFrom: result.transcoded[p],
                        sourceSize: result.sourceSizes[p])
        }
        if let t = result.transcoder {
            transcode = Transcode(transcoder: t, clips: result.transcoded.count, sourceBytes: result.sourceByteCount ?? 0)
            if options.verification == .readBack { verification = "Read-back of every destination, against the transcoder's checksums" }
        }
        // Sizes come from the first destination's copy (identical by construction when verified).
        if let first = result.destinations.first?.url {
            for i in files.indices {
                files[i].size = (try? FileManager.default.attributesOfItem(atPath: first.appendingPathComponent(files[i].path).path)[.size] as? NSNumber)?.uint64Value
                    ?? (try? FileManager.default.attributesOfItem(atPath: result.source.appendingPathComponent(files[i].path).path)[.size] as? NSNumber)?.uint64Value ?? 0
            }
        }
    }

    /// The certificate of a cloud copy: one destination (the cloud folder), the files it was checked
    /// against, and how (read-back or the provider's checksum).
    public init(cloud r: CloudResult, options: CloudOptions, project: ProjectInfo, card: String, info: CardInfo?,
                reportNumber: String, host: String = ProcessInfo.processInfo.hostName) {
        self.reportNumber = reportNumber
        jobID = r.jobID.uuidString
        self.project = project.name
        shootDay = project.shootDay
        self.card = card
        media = info?.media.rawValue ?? "DATA"
        format = info?.formatDescription ?? ""
        source = r.source.path
        operatorName = project.operatorName
        self.host = host
        tool = "AlphaReplica \(ReplicaVersion.string) · rclone"
        algorithms = (options.algorithms.isEmpty ? [.xxh128] : options.algorithms).map(\.name)
        verification = r.verification
        rereadSource = false
        started = r.started
        finished = r.finished
        fileCount = r.fileCount
        byteCount = r.byteCount
        sealed = r.state == .sealed
        warnings = r.warnings
        destinations = [Destination(path: r.target.rcloneSpec, state: r.state.rawValue, filesVerified: r.filesVerified, healed: r.healed,
                                    failures: r.failures.map(\.description), mhlFile: r.mhlGeneration, mhlSHA256: r.mhlSHA256)]
        files = r.hashes.keys.sorted().map { p in
            File(path: p, size: r.sizes[p] ?? 0, hashes: Dictionary(uniqueKeysWithValues: (r.hashes[p] ?? [:]).map { ($0.key.name, $0.value) }))
        }
        upload = Upload(files: r.uploadedFiles, bytes: r.uploadedBytes, checkedWith: r.verificationHash, readBack: !r.verification.hasPrefix("Provider"))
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
        // Only an HDE offload has this column (at the end, so that other readers are not moved).
        if transcode != nil { header += ["encoded_from", "source_size"] }
        var lines = [header.joined(separator: ",")]
        for f in files {
            var row = [q(f.path), String(f.size)] + algorithms.map { q(f.hashes[$0] ?? "") }
            for d in destinations {
                let failed = d.failures.contains { $0.hasPrefix(f.path + ":") }
                row.append(failed ? "failed" : d.state == "sealed" ? "verified" : d.state == "verified" ? "provider checksum" : d.state)
            }
            if transcode != nil { row += [q(f.encodedFrom ?? ""), String(f.shownSize)] }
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
