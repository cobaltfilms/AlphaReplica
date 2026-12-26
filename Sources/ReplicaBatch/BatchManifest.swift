import Foundation
import ReplicaHash
import ReplicaEngine

/// Something wrong with a batch, said so that whoever wrote it (often a program) can mend it.
public struct BatchProblem: Codable, Sendable, Equatable, CustomStringConvertible {
    /// The job it is about; nil for the batch as a whole.
    public var job: String?
    /// The key of the manifest it is about ("from", "to"…).
    public var field: String?
    public var message: String
    public init(job: String? = nil, field: String? = nil, _ message: String) { self.job = job; self.field = field; self.message = message }
    public var description: String {
        [job.map { "job \($0)" }, field].compactMap { $0 }.joined(separator: ", ") + (job == nil && field == nil ? "" : ": ") + message
    }
}

/// A batch that cannot run: every problem found, not only the first.
public struct BatchRefused: Error, CustomStringConvertible {
    public var problems: [BatchProblem]
    public init(_ problems: [BatchProblem]) { self.problems = problems }
    public var description: String { "this batch cannot be used, nothing was done:\n" + problems.map { "  ✗ \($0)" }.joined(separator: "\n") }
}

/// One copy of a batch, its defaults applied and its paths made absolute.
public struct BatchJob: Codable, Sendable, Equatable {
    public var id: String
    public var from: String
    /// The folder's name at each destination.
    public var label: String
    /// Only these files or folders of `from` (relative paths); nil: everything.
    public var include: [String]?
    /// The folders `label` is created in.
    public var to: [String] = []
    /// nil, here and below: what COPY's settings say in the app.
    public var hash: [HashAlgorithm]?
    public var verify: VerificationMode?
    public var rereadSource: Bool?
    /// Files already sealed at a destination are kept as they are, as COPY always does.
    public var incremental = true
    public var ignore: [String] = []

    // Below: only for a batch the app makes itself (a Cockpit copy, docs/bridge.md § 13). A manifest
    // cannot say them; optional, because batches kept by an earlier version have none.

    /// Started once these jobs of the batch are over, however they ended: this one fills a folder
    /// they fill too, and two copies never write in one folder at once.
    public var after: [String]?
    /// What the operator reads instead of `label`, which is empty when the files go straight into `to`.
    public var title: String?

    public init(id: String, from: String, label: String, include: [String]? = nil, to: [String] = []) {
        self.id = id; self.from = from; self.label = label; self.include = include; self.to = to
    }

    public var shownLabel: String { title ?? label }
    public var source: URL { URL(fileURLWithPath: from, isDirectory: true) }
    public var destinations: [URL] { to.map { p in
        let u = URL(fileURLWithPath: p, isDirectory: true)
        return label.isEmpty ? u : u.appendingPathComponent(label, isDirectory: true)
    } }
}

/// What `replica batch add` reads (docs/scripting.md): several copies described in one JSON document,
/// prepared in the app, where the operator or the program that wrote it starts them.
///
/// The document is read strictly: an unknown key, a relative path or a wrong type is refused with its
/// place, because the author is often a program that would otherwise believe an option was obeyed.
public struct Batch: Codable, Sendable, Equatable {
    public static let version = 1
    public var name = ""
    /// A line for the operator, shown under the name in the app.
    public var note = ""
    public var jobs: [BatchJob] = []

    static let batchKeys: Set<String> = ["$schema", "version", "name", "note", "defaults", "jobs"]
    static let optionKeys: Set<String> = ["to", "hash", "verify", "incremental", "rereadSource", "ignore"]
    static let jobKeys: Set<String> = optionKeys.union(["id", "from", "label", "include"])

    public init() {}

    /// Reads a manifest; throws `BatchRefused` with everything that is wrong in it. Looks at no disk.
    public init(manifest data: Data) throws {
        let any: Any
        do { any = try JSONSerialization.jsonObject(with: data) }
        catch {
            let why = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
            throw BatchRefused([BatchProblem("this is not valid JSON: \(why)")])
        }
        guard let top = any as? [String: Any] else { throw BatchRefused([BatchProblem("the batch must be a JSON object with a \"jobs\" list")]) }
        var problems: [BatchProblem] = []
        let r = Reader(top, job: nil, known: Self.batchKeys, prefix: "") { problems.append($0) }
        if let v = r.integer("version", 1...Int.max), v != Self.version {
            throw BatchRefused([BatchProblem(field: "version", "this AlphaReplica reads version \(Self.version) batches, not \(v)")])
        }
        name = r.string("name") ?? ""
        note = r.string("note") ?? ""

        var defaults: [String: Any] = [:]
        if let d = top["defaults"] {
            if let d = d as? [String: Any] {
                defaults = d
                // Checked once here, on their own: a mistake in them is not repeated for every job.
                var j = BatchJob(id: "", from: "", label: "")
                Self.options(Reader(d, job: nil, known: Self.optionKeys, prefix: "defaults.") { problems.append($0) }, into: &j)
            } else { problems.append(BatchProblem(field: "defaults", "must be an object")) }
        }
        guard let list = top["jobs"] as? [Any], !list.isEmpty else {
            problems.append(BatchProblem(field: "jobs", "must be a list with at least one job"))
            throw BatchRefused(problems)
        }
        var ids = Set<String>()
        for (i, item) in list.enumerated() {
            guard let o = item as? [String: Any] else { problems.append(BatchProblem(job: "#\(i + 1)", "must be an object")); continue }
            let id = (o["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "job\(i + 1)"
            let r = Reader(o, job: id, known: Self.jobKeys, prefix: "") { problems.append($0) }
            _ = r.string("id")
            if !ids.insert(id).inserted { problems.append(BatchProblem(job: id, field: "id", "another job has this id")) }
            var job = BatchJob(id: id, from: "", label: "")
            Self.options(Reader(defaults, job: id, known: Self.optionKeys, prefix: "") { _ in }, into: &job)
            Self.options(r, into: &job)
            if o["from"] == nil { problems.append(BatchProblem(job: id, field: "from", "is needed: the folder to copy")) }
            job.from = r.path("from") ?? ""
            job.label = r.string("label") ?? (job.from as NSString).lastPathComponent
            if !job.from.isEmpty, let why = Self.relativeProblem(job.label) { problems.append(BatchProblem(job: id, field: "label", why)) }
            job.include = r.strings("include")
            if job.include?.isEmpty == true { problems.append(BatchProblem(job: id, field: "include", "is empty: leave it out to copy everything")) }
            for p in job.include ?? [] {
                if let why = Self.relativeProblem(p) { problems.append(BatchProblem(job: id, field: "include", "“\(p)” \(why)")) }
            }
            if job.to.isEmpty { problems.append(BatchProblem(job: id, field: "to", "is needed: at least one folder, here or in \"defaults\"")) }
            jobs.append(job)
        }
        if !problems.isEmpty { throw BatchRefused(problems) }
    }

    private static func options(_ r: Reader, into j: inout BatchJob) {
        if let v = r.paths("to") { j.to = v }
        if let v = r.strings("hash") {
            do { j.hash = try HashAlgorithm.parseList(v.joined(separator: ",")) }
            catch { r.problem("hash", "takes \(HashAlgorithm.allCases.map(\.name).joined(separator: ", "))") }
        }
        if let v = r.choice("verify", ["readback", "size"]) { j.verify = VerificationMode(rawValue: v) }
        if let v = r.bool("incremental") { j.incremental = v }
        if let v = r.bool("rereadSource") { j.rereadSource = v }
        if let v = r.strings("ignore") { j.ignore = v }
    }

    /// Why `p` is not a plain path below a folder, or nil.
    public static func relativeProblem(_ p: String) -> String? {
        if p.isEmpty || p == "/" { return "is empty" }
        if p.hasPrefix("/") || p.hasPrefix("~") { return "must be a relative path" }
        if p.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) { return "must not hold “.” or “..”" }
        if p.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return "holds a control character" }
        return nil
    }

    /// Typed access to one JSON object, reporting what does not fit.
    private struct Reader {
        let o: [String: Any], job: String?, prefix: String
        let report: (BatchProblem) -> Void
        init(_ o: [String: Any], job: String?, known: Set<String>, prefix: String, report: @escaping (BatchProblem) -> Void) {
            self.o = o; self.job = job; self.prefix = prefix; self.report = report
            for k in o.keys.sorted() where !known.contains(k) {
                problem(k, "is not a key AlphaReplica knows here (\(known.filter { $0 != "$schema" }.sorted().joined(separator: ", ")))")
            }
        }
        func problem(_ k: String, _ m: String) { report(BatchProblem(job: job, field: prefix + k, m)) }
        /// JSON's true/false and numbers are both NSNumber: told apart, so that 1 is not taken for true.
        private func isBool(_ v: Any) -> Bool { CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() }
        func bool(_ k: String) -> Bool? {
            guard let v = o[k] else { return nil }
            guard isBool(v), let b = v as? Bool else { problem(k, "must be true or false"); return nil }
            return b
        }
        func integer(_ k: String, _ range: ClosedRange<Int>) -> Int? {
            guard let v = o[k] else { return nil }
            guard !isBool(v), let n = v as? Int, range.contains(n) else {
                problem(k, "must be a whole number" + (range.upperBound == .max ? "" : " from \(range.lowerBound) to \(range.upperBound)")); return nil
            }
            return n
        }
        func string(_ k: String) -> String? {
            guard let v = o[k] else { return nil }
            guard let s = v as? String else { problem(k, "must be a string"); return nil }
            return s
        }
        func choice(_ k: String, _ of: [String]) -> String? {
            guard let s = string(k) else { return nil }
            guard of.contains(s) else { problem(k, "must be \(of.map { "\"\($0)\"" }.joined(separator: " or "))"); return nil }
            return s
        }
        /// A list of strings, or one string for a list of one.
        func strings(_ k: String) -> [String]? {
            guard let v = o[k] else { return nil }
            if let s = v as? String { return [s] }
            guard let a = v as? [String] else { problem(k, "must be a string or a list of strings"); return nil }
            return a
        }
        /// An absolute path, or one below the home folder ("~/…"). A relative one is refused: whoever runs
        /// the batch may not be in the folder its author had in mind.
        private func absolute(_ k: String, _ s: String) -> String? {
            let p = (s as NSString).expandingTildeInPath
            guard p.hasPrefix("/") else { problem(k, "“\(s)” must be an absolute path"); return nil }
            return URL(fileURLWithPath: p).standardizedFileURL.path
        }
        func path(_ k: String) -> String? { string(k).flatMap { absolute(k, $0) } }
        func paths(_ k: String) -> [String]? { strings(k).map { $0.compactMap { absolute(k, $0) } } }
    }
}
