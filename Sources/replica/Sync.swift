import Foundation
import ReplicaEngine
import ReplicaSync

let syncUsage = """
  replica sync <folder A> <folder B> [options]
      Complete two folders from each other: what is on one side only goes to the other. A file that is
      there under another name or in another folder ("5 %" and "5%", "Show" and "Show (2013)", with or
      without "Season 1/") is recognised by its contents and not copied twice, and new files go into the
      folder that corresponds. Without --apply it only compares: nothing is written on either side.
      Never deletes or replaces a file; every copy is read back. See docs/sync.md.
        --apply             do it (default: show what would be done)
        --only a-to-b | b-to-a   copy one way only
        --names-from a | b  also rename the other side's files and folders as on this side
        --copy-similar      copy too what only looks like something on the other side
        --ignore PATTERN    leave these out (repeatable): a name (*.db) or a path (System_Backups)
        --checksum          read files whole to compare them, those at the same path too (hours on
                            a big library; default: size, and three pieces of files moved or renamed)
        --report FILE       write the full list as a table (TSV), outside both folders
        --parallel N        files copied at the same time (default 4)
        --json              print the plan (and what was done) as JSON on stdout, errors too
        --progress          one JSON line on stderr every 2 s while copying
  replica sync --plan <plan.json|-> [--apply] [--parallel N] [--json] [--progress]
      Carry out a plan that --json printed, as a script or a person left it: only its copy-… and
      rename-… lines are done, nothing is compared again. Without --apply: only check the file.
  replica sync schema       the JSON Schema of a plan
      Exit status: 0 compared or done, 1 a file failed, 2 refused and nothing was done, 4 stopped.
"""

private struct SyncAnswer: Encodable { var error: String; var problems: [SyncDocument.Problem] }

func runSync(_ a: Args) -> Int32 {
    func fail(_ message: String, _ problems: [SyncDocument.Problem] = [], code: Int32) -> Int32 {
        if a.flags.contains("--json") {
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print((try? e.encode(SyncAnswer(error: message, problems: problems))).map { String(decoding: $0, as: UTF8.self) } ?? "{}")
        } else {
            stderr("replica: \(t(message))")
            for p in problems { stderr("  ✗ \(p.item.map { "item \($0): " } ?? "")\(t(p.message))") }
        }
        return code
    }
    do { return try syncCommand(a) }
    catch let e as UsageError { return fail(e.description, code: 2) }
    catch let e as SyncError { return fail(e.description, code: 2) }
    catch let e as SyncDocument.Refused { return fail("the plan cannot be used; nothing was done", e.problems, code: 2) }
    catch CopyError.cancelled { return fail("Stopped; nothing was written.", code: 4) }
    catch { return fail("\(error)", code: 1) }
}

private func syncCommand(_ a: Args) throws -> Int32 {
    if a.positional == ["schema"] {
        let d = try JSONSerialization.data(withJSONObject: SyncDocument.schema, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: d, as: UTF8.self)); return 0
    }
    let known: Set<String> = ["--apply", "--only", "--names-from", "--copy-similar", "--ignore", "--checksum", "--report", "--parallel", "--json", "--progress", "--plan"]
    if let odd = a.flags.union(a.options.keys).subtracting(known).sorted().first { throw UsageError("sync does not take \(odd)") }
    let given = a.value("--plan")
    if given != nil {
        if let odd = a.flags.union(a.options.keys).subtracting(["--plan", "--apply", "--parallel", "--json", "--progress"]).sorted().first {
            throw UsageError("sync --plan does not take \(odd): the plan says what is done")
        }
        guard a.positional.isEmpty else { throw UsageError("sync --plan takes no folder: the plan names them") }
    } else { guard a.positional.count == 2 else { throw UsageError("sync needs two folders, or --plan FILE") } }
    func folder(_ p: String) -> URL { URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true) }
    var options = SyncOptions()
    if let o = a.value("--only") {
        guard let side = ["a-to-b": SyncSide.a, "b-to-a": .b][o] else { throw UsageError("--only takes a-to-b or b-to-a") }
        options.only = side
    }
    if let n = a.value("--names-from") {
        guard let side = SyncSide(rawValue: n) else { throw UsageError("--names-from takes a or b") }
        options.namesFrom = side
    }
    options.copySimilar = a.flags.contains("--copy-similar")
    options.checkSame = a.flags.contains("--checksum")
    let parallel = a.value("--parallel").map { Int($0) } ?? 4
    guard let parallel, (1...32).contains(parallel) else { throw UsageError("--parallel takes 1 to 32") }

    var document: SyncDocument?
    if let given {
        let data: Data
        do { data = given == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: folder(given)) }
        catch { throw UsageError("\(given) cannot be read: \(error.localizedDescription)") }
        document = try SyncDocument(json: data)
    }
    let run = try SyncRun(a: folder(document?.a ?? a.positional[0]), b: folder(document?.b ?? a.positional[1]))
    let reportURL = a.value("--report").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    if let r = reportURL, run.contains(r.deletingLastPathComponent()) { throw UsageError("--report must be outside the two folders") }

    let stops = SignalStops(quitting: "Quitting now.") { _ in stderr("\nStopping…"); run.cancel() }
    defer { stops.cancel() }
    let json = a.flags.contains("--json")
    var plan: SyncPlan, done = 0
    if let d = document { (plan, done) = run.remaining(d.plan) }
    else {
        stderr("Comparing \(t(run.a.path)) (A) and \(t(run.b.path)) (B)…")
        plan = try run.plan(options, ignore: a.options["--ignore"] ?? [])
        document = SyncDocument(plan, a: run.a, b: run.b)
    }
    guard var document else { return 1 }
    if let r = reportURL { try syncTable(document).write(to: r, atomically: true, encoding: .utf8) }
    if !json {
        if given == nil { printSync(plan, reportURL) }
        else { print("\(plan.moves.count) to rename, \(plan.copies.count) to copy (\(ByteCount.format(plan.bytes(from: .a) + plan.bytes(from: .b)))), \(done) already done.") }
    }
    guard a.flags.contains("--apply") else {
        if json { print(try document.json()) } else { print("\nNothing was written. Add --apply to do it.") }
        return 0
    }
    let line = SyncLine(total: plan.bytes(from: .a) + plan.bytes(from: .b), count: plan.copies.count, json: a.flags.contains("--progress"))
    let o = try run.apply(plan, parallel: parallel) { bytes, files in line.show(bytes, files) }
    line.end()
    if json {
        document.result = .init(o, alreadyDone: done)
        print(try document.json())
    } else {
        print("\nDone: \(o.moved) renamed, \(o.copied) files copied and read back (\(ByteCount.format(o.bytes))), \(o.failures.count) failed\(o.stopped ? "; stopped before the end, run it again to go on" : "").")
        for f in o.failures { print("  ✗ \(f.side.rawValue.uppercased()): \(t(f.path)): \(t(f.detail))") }
    }
    return o.stopped ? 4 : o.failures.isEmpty ? 0 : 1
}

/// The progress line on a terminal, or JSON lines for a program.
private final class SyncLine: @unchecked Sendable {
    let total: UInt64, count: Int, json: Bool, tty = isatty(STDERR_FILENO) == 1
    private var last = Date.distantPast
    init(total: UInt64, count: Int, json: Bool) { self.total = total; self.count = count; self.json = json }
    /// Called under the run's lock.
    func show(_ bytes: Int64, _ files: Int) {
        guard json || tty, Date().timeIntervalSince(last) > (json ? 2 : 0.2) else { return }
        last = Date()
        let done = UInt64(max(0, bytes))
        if json { stderr(#"{"bytes":\#(done),"totalBytes":\#(total),"files":\#(files),"totalFiles":\#(count)}"#); return }
        FileHandle.standardError.write(Data("\r\u{1B}[K  \(ByteCount.format(done)) / \(ByteCount.format(total))  \(files)/\(count) files".utf8))
    }
    func end() { if tty && !json { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) } }
}

private func printSync(_ p: SyncPlan, _ report: URL?) {
    func list<T>(_ title: String, _ items: [T], _ line: (T) -> String) {
        guard !items.isEmpty else { return }
        print("\n\(title): \(items.count)")
        for i in items.prefix(12) { print("  " + line(i)) }
        if items.count > 12 { print("  … \(items.count - 12) more\(report == nil ? " (--report FILE lists them all)" : "")") }
    }
    print("\(p.same) files are the same on both sides.")
    list("Renamed", p.moves) { "\($0.side.rawValue.uppercased()): \(t($0.file.path)) → \(t($0.to))" }
    for side in [SyncSide.a, .b] {
        let to = side.other.rawValue.uppercased()
        list("Copied \(side.rawValue.uppercased()) → \(to), \(ByteCount.format(p.bytes(from: side)))", p.copies.filter { $0.from == side }) {
            t($0.file.path) + ($0.elsewhere ? "\n      into \(to): \(t($0.to))" : "")
        }
    }
    list("Already on both sides, named or placed differently (not copied)", p.renamed) { "A: \(t($0.a.path))\n  B: \(t($0.b.path))" }
    list("Second copies of a file the other side has (not copied)", p.duplicates) {
        "\($0.side.rawValue.uppercased()): \(t($0.file.path))\n      as \($0.side.other.rawValue.uppercased()): \(t($0.like))"
    }
    list("TO DECIDE: two versions, neither copied", p.conflicts) {
        "A: \(t($0.a.path)) (\(ByteCount.format($0.a.size)))\n  B: \(t($0.b.path)) (\(ByteCount.format($0.b.size)))\n      \($0.why)"
    }
    list("TO DECIDE: not copied, may be there already (--copy-similar copies those that only look alike)", p.held) {
        "\($0.side.rawValue.uppercased()): \(t($0.file.path))\n      \(t($0.why))\($0.like.isEmpty ? "" : ": \(t($0.like))")"
    }
    if let r = report { print("\nFull list: \(t(r.path))") }
}

/// The plan as a table: one row per file that is not simply the same on both sides.
private func syncTable(_ d: SyncDocument) -> String {
    let rows = d.items.map { [$0.action.rawValue, $0.a ?? "", $0.b ?? "", $0.sizeA.map { "\($0)" } ?? "", $0.sizeB.map { "\($0)" } ?? "", $0.why ?? ""] }
    return ([["action", "a", "b", "sizeA", "sizeB", "why"]] + rows)
        .map { $0.map { $0.replacingOccurrences(of: "[\t\n\r]", with: " ", options: .regularExpression) }.joined(separator: "\t") + "\n" }.joined()
}
