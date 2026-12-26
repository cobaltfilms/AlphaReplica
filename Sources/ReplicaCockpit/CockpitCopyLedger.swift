import Foundation
import ReplicaBatch

/// The Cockpit copies this Mac has taken, on disk: which disk is which volume, which batch writes them,
/// and what Cockpit has been told. A disk's end is sent until Cockpit has it, across restarts.
public final class CockpitCopyLedger {
    public struct Disk: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        /// The folder that is the disk here (/Volumes/…).
        public var path: String
        public var volume: String
        public var volumeUUID: String?
        /// nil while it is being written. A failed one may still be sealed later; sealed and stopped are final.
        public var state: CockpitDiskState?
        public var files = 0
        public var bytes: UInt64 = 0
        public var message = ""
        /// The state Cockpit has accepted (or refused for good).
        public var told: CockpitDiskState?
        public init(id: String, name: String, path: String, volume: String, volumeUUID: String?) {
            self.id = id; self.name = name; self.path = path; self.volume = volume; self.volumeUUID = volumeUUID
        }
        public var isWriting: Bool { state == nil || state == .failed }
    }
    public struct Entry: Codable, Equatable, Sendable {
        public var copy: String
        public var name: String
        public var claim: String
        /// nil: Cockpit has not said yes yet, or the batch was not written.
        public var batch: String?
        public var seq = 0
        public var disks: [Disk]
        /// Its batch is gone: what failed is not tried again.
        public var closed = false
        public init(copy: String, name: String, claim: String, disks: [Disk]) { self.copy = copy; self.name = name; self.claim = claim; self.disks = disks }

        /// What Cockpit still has to hear.
        public var untold: [Disk] { disks.filter { $0.state != nil && $0.state != $0.told } }
        /// Nothing more can happen, and Cockpit knows it.
        public var isOver: Bool { untold.isEmpty && (closed || disks.allSatisfy { $0.state == .sealed || $0.state == .stopped }) }
        /// The volumes it still may write on.
        public var volumesInUse: [String] { closed ? [] : disks.filter(\.isWriting).map(\.path) }

        /// Takes in where the batch is; nil: there is no batch any more, or there never was one.
        public mutating func follow(_ s: BatchStatus?) {
            if s == nil || s?.state == .removed { closed = true }
            for i in disks.indices where disks[i].isWriting {
                guard let s else { if disks[i].state == nil { disks[i].state = .stopped }; continue }
                let st = Standing(s, disk: disks[i].path)
                if st.sealed {
                    disks[i].state = .sealed; disks[i].files = st.files; disks[i].bytes = st.bytes; disks[i].message = ""
                } else if s.state == .removed {
                    if disks[i].state == nil { disks[i].state = .stopped }
                } else if s.state == .failed {
                    disks[i].state = .failed; disks[i].message = st.message
                }
            }
        }
    }

    /// Where one disk of a batch is.
    public struct Standing: Equatable, Sendable {
        /// Everything it was to receive is there and was read back.
        public var sealed: Bool
        public var files: Int
        public var bytes: UInt64
        /// Of the copy going on, else "queued" or "paused".
        public var phase: String
        public var copied: UInt64
        public var message: String

        public init(_ s: BatchStatus, disk: String) {
            var ends: [(job: BatchStatus.Job, destination: BatchStatus.Destination)] = []
            for j in s.jobs { if let d = j.destinations.first(where: { $0.path == disk || $0.path.hasPrefix(disk + "/") }) { ends.append((j, d)) } }
            sealed = !ends.isEmpty && ends.allSatisfy { $0.destination.state == "sealed" }
            files = ends.reduce(0) { $0 + $1.job.files }
            bytes = ends.reduce(0) { $0 + $1.job.bytes }
            phase = ends.first { $0.job.state == .running }?.job.phase ?? (s.state.isActive ? "queued" : "paused")
            copied = ends.reduce(0) { sum, e in
                if e.destination.state == "sealed" || e.job.state == .done { return sum + e.job.bytes }
                guard e.job.state == .running else { return sum }
                // Read back after it is all copied: the bar does not start over.
                return sum + (e.job.phase == "copying" || e.job.phase == "scanning" ? UInt64(Double(e.job.bytes) * (e.job.phase == "copying" ? e.job.percent ?? 0 : 0) / 100) : e.job.bytes)
            }
            let bad = ends.filter { $0.destination.state != "sealed" }
            if let f = bad.lazy.compactMap({ $0.destination.failures.first }).first {
                let n = bad.reduce(0) { $0 + $1.destination.failureCount }
                message = (f.path.isEmpty ? f.detail : "\(f.path): \(f.detail)") + (n > 1 ? " (and \(n - 1) more)" : "")
            } else { message = bad.lazy.compactMap(\.job.messages.last).first ?? "" }
        }
    }

    private struct File: Codable { var version = 1; var entries: [Entry] }
    private let url: URL?
    public private(set) var entries: [Entry] = []
    /// Why the file could not be read or written.
    public private(set) var problem: String?

    /// `url` nil: kept in memory only.
    public init(url: URL?) {
        self.url = url
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do { entries = try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).entries }
        catch {
            let aside = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: aside)
            problem = "The record of Cockpit's copies could not be read; it is kept as \(aside.lastPathComponent)."
        }
    }
    /// Written at once. False when it could not be: nothing is then taken from Cockpit.
    @discardableResult
    public func set(_ e: Entry) -> Bool {
        let i = entries.firstIndex { $0.claim == e.claim }
        if let i, entries[i] == e { return true }
        if let i { entries[i] = e } else { entries.append(e) }
        return save()
    }
    public func remove(claim: String) { entries.removeAll { $0.claim == claim }; save() }

    @discardableResult
    private func save() -> Bool {
        guard let url else { return true }
        do {
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try e.encode(File(entries: entries)).write(to: url, options: .atomic)
            problem = nil
            return true
        } catch { problem = "The record of Cockpit's copies could not be written: \(error.localizedDescription)"; return false }
    }
}
