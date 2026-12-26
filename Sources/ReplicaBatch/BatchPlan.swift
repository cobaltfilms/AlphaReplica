import Foundation
import ReplicaMHL
import ReplicaEngine
import ReplicaKit

/// What a batch would do, worked out by reading the disks and writing nothing (`replica batch check`).
/// The app works it out again when the batch is started, and copies nothing when it holds a problem.
public struct BatchPlan: Codable, Sendable, Equatable {
    public struct Destination: Codable, Sendable, Equatable {
        public var path: String
        public var exists: Bool
        /// What is not there yet, by size.
        public var bytesToWrite: UInt64
        public var freeBytes: UInt64?
    }
    public struct Job: Codable, Sendable, Equatable {
        public var id: String
        public var from: String
        public var label: String
        /// What the source looks like ("Sony · XDCAM / X-OCN").
        public var format: String
        public var files: Int
        public var bytes: UInt64
        public var destinations: [Destination]
        public var warnings: [String]
        public init(id: String, from: String, label: String, format: String, files: Int, bytes: UInt64, destinations: [Destination], warnings: [String]) {
            self.id = id; self.from = from; self.label = label; self.format = format; self.files = files; self.bytes = bytes
            self.destinations = destinations; self.warnings = warnings
        }
    }
    public var ok: Bool
    public var name: String
    public var files: Int
    public var bytes: UInt64
    public var jobs: [Job]
    public var problems: [BatchProblem]

    /// `jobs`: those to look at (a batch started again leaves out what is already copied).
    public init(ok: Bool, name: String, files: Int, bytes: UInt64, jobs: [Job], problems: [BatchProblem]) {
        self.ok = ok; self.name = name; self.files = files; self.bytes = bytes; self.jobs = jobs; self.problems = problems
    }

    /// Reads the disks (slowly, on a share with many files): not on the main thread.
    public static func make(_ batch: Batch, only: Set<String>? = nil) -> BatchPlan {
        let jobs = batch.jobs.filter { only?.contains($0.id) ?? true }
        var problems = clashes(jobs)
        var out: [Job] = []
        var need: [String: (bytes: UInt64, free: UInt64)] = [:]
        for j in jobs {
            func problem(_ field: String, _ m: String) { problems.append(BatchProblem(job: j.id, field: field, m)) }
            var warnings: [String] = []
            var usable: [URL] = []
            for (parent, dest) in zip(j.to, j.destinations) {
                if let why = destinationProblem(parent) { problem("to", why) } else { usable.append(dest) }
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: j.from, isDirectory: &isDir) else {
                problem("from", "\(j.from) is not mounted or does not exist"); continue
            }
            guard isDir.boolValue else {
                let f = j.from as NSString
                problem("from", "is a file: give its folder, \"from\": \"\(f.deletingLastPathComponent)\", \"include\": [\"\(f.lastPathComponent)\"], and a \"label\"")
                continue
            }
            // The same files the engine will take (`CopyEngine.scan`).
            var files: [(path: String, size: UInt64)] = []
            let selection = j.include.map(PathSelection.init)
            let ignore = MHLIgnore(MHLIgnore.defaultPatterns + MHLIgnore.volumeNoise + j.ignore)
            do {
                var folders: [String] = []
                try FileScan.walk(root: j.source, ignore: ignore, only: selection) { rel, dir, v in
                    if dir { folders.append(rel) } else { files.append((rel, UInt64(v.fileSize ?? 0))) }
                }
                for w in selection?.missing(from: folders + files.map(\.path)) ?? [] { problem("include", "“\(w)” is not in \(j.from)") }
            } catch { problem("from", "cannot be read: \(error.localizedDescription)"); continue }
            let bytes = files.reduce(UInt64(0)) { $0 + $1.size }
            if files.isEmpty { warnings.append("there is no file to copy") }

            var dests: [Destination] = []
            for d in usable {
                let exists = FileManager.default.fileExists(atPath: d.path)
                var present: UInt64 = 0
                var different: [String] = []
                if exists {
                    for f in files {
                        guard let there = size(d.appendingPathComponent(f.path)) else { continue }
                        if there == f.size { present += f.size } else { different.append(f.path) }
                    }
                }
                if let first = different.first {
                    warnings.append("\(d.path) already holds \(different.count) file\(different.count == 1 ? "" : "s") of the same name and another size (\(first)…): AlphaReplica never replaces them, and that copy will not be sealed")
                }
                let space = VolumeSpace.query(d)
                dests.append(Destination(path: d.path, exists: exists, bytesToWrite: bytes - present, freeBytes: space?.free))
                if let space {
                    // Jobs that fill the same volume add up.
                    let v = volume(of: d)
                    need[v] = ((need[v]?.bytes ?? 0) + bytes - present, min(need[v]?.free ?? .max, space.free))
                }
            }
            out.append(Job(id: j.id, from: j.from, label: j.shownLabel, format: CardDetector.detect(root: j.source).formatDescription, files: files.count,
                           bytes: bytes, destinations: dests, warnings: warnings))
        }
        for (v, n) in need.sorted(by: { $0.key < $1.key }) where n.bytes > n.free {
            problems.append(BatchProblem(field: "to", "\(v) needs \(ByteCount.format(n.bytes)) for this batch and has \(ByteCount.format(n.free)) free"))
        }
        return BatchPlan(ok: problems.isEmpty, name: batch.name, files: out.reduce(0) { $0 + $1.files }, bytes: out.reduce(0) { $0 + $1.bytes },
                         jobs: out, problems: problems)
    }

    /// Jobs that would write into one another, or read what another is writing.
    /// A job may fill a folder another one fills when it waits for it (`BatchJob.after`).
    static func clashes(_ jobs: [BatchJob]) -> [BatchProblem] {
        var out: [BatchProblem] = []
        let after = Dictionary(jobs.map { ($0.id, $0.after ?? []) }, uniquingKeysWith: { a, _ in a })
        func waits(_ job: String, for other: String) -> Bool {
            var seen: Set<String> = [], next = after[job] ?? []
            while let id = next.popLast() {
                if id == other { return true }
                if seen.insert(id).inserted { next += after[id] ?? [] }
            }
            return false
        }
        var taken: [(job: String, key: String)] = []
        for j in jobs {
            for d in j.destinations {
                let k = key(d)
                if overlap(k, key(j.source)) {
                    out.append(BatchProblem(job: j.id, field: "to", "\(d.path) and the source \(j.from) are one inside the other"))
                }
                if let t = taken.first(where: { overlap($0.key, k) && !waits(j.id, for: $0.job) && !waits($0.job, for: j.id) }) {
                    out.append(BatchProblem(job: j.id, field: "label", "\(d.path) is also written by \(t.job == j.id ? "this job (\"to\" names it twice)" : "job \(t.job)"): give each copy its own folder"))
                }
                taken.append((j.id, k))
            }
        }
        for j in jobs {
            let k = key(j.source)
            for t in taken where t.job != j.id && overlap(t.key, k) {
                out.append(BatchProblem(job: j.id, field: "from", "job \(t.job) writes there: run it in a later batch, once that copy is sealed"))
            }
        }
        return out
    }

    /// A path as macOS compares it: links followed, case and Unicode form ignored.
    public static func key(_ u: URL) -> String {
        // Links are followed up to what exists: the rest of the path is still to be created.
        var base = u.standardizedFileURL, rest: [String] = []
        while !FileManager.default.fileExists(atPath: base.path), base.path != "/" {
            rest.insert(base.lastPathComponent, at: 0)
            base = base.deletingLastPathComponent()
        }
        let real = realpath(base.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? base.path
        return ([real == "/" ? "" : real] + rest).joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased()
    }
    public static func overlap(_ a: String, _ b: String) -> Bool { a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/") }

    /// Why nothing can be written in `parent`, or nil. A folder below it that does not exist is created;
    /// a volume that is not mounted is not (the copy would land on the Mac's own disk).
    static func destinationProblem(_ parent: String) -> String? {
        let parts = parent.split(separator: "/")
        if parts.first == "Volumes" {
            guard parts.count > 1 else { return "\(parent) is not a volume" }
            let v = "/Volumes/\(parts[1])"
            var here = stat(), up = stat()
            guard lstat(v, &here) == 0 else { return "the volume \(v) is not mounted" }
            // A folder left behind by a volume that went away is on the same device as /Volumes itself.
            if here.st_mode & S_IFMT == S_IFDIR, stat("/Volumes", &up) == 0, here.st_dev == up.st_dev { return "the volume \(v) is not mounted (an empty folder has its name)" }
        }
        var isDir: ObjCBool = false
        var u = URL(fileURLWithPath: parent)
        while !FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), u.path != "/" { u = u.deletingLastPathComponent() }
        if !isDir.boolValue { return "\(u.path) is a file, not a folder" }
        if access(u.path, W_OK) != 0 { return "\(u.path) cannot be written to (\(String(cString: strerror(errno))))" }
        return nil
    }

    private static func volume(of u: URL) -> String {
        var p = u
        while !FileManager.default.fileExists(atPath: p.path), p.path != "/" { p = p.deletingLastPathComponent() }
        var st = statfs()
        guard statfs(p.path, &st) == 0 else { return p.path }
        return withUnsafeBytes(of: st.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func size(_ u: URL) -> UInt64? {
        var st = stat()
        return lstat(u.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG ? UInt64(st.st_size) : nil
    }
}
