import Foundation
import ReplicaEngine
import ReplicaSync

let syncUsage = """
  replica sync <folder A> <folder B> [options]
      Bring two folders together: what is on one side only goes to the other. A file that is there under
      another name or in another folder ("5 %" and "5%", "Show" and "Show (2013)", with or without
      "Season 1/") is recognised by its contents and not copied twice, and new files go into the folder
      that corresponds. Without --apply it only compares: nothing is written on either side.
      Every copy is read back; what is replaced or removed goes to that side's archive. See docs/sync.md.
        --apply             do it (default: show what would be done)
        --only a-to-b | b-to-a   copy one way only
        --mirror a | b      make the other side the same as this one: also replaces and removes there
        --folders-from a | b  arrange the other side's folders as on this side, empty ones too
        --names-from a | b  the same, and the files' names too
        --two-versions ask | newer | a | b   one path, two contents: which one wins (default: ask, neither)
        --copy-similar      copy too what only looks like something on the other side
        --ignore PATTERN    leave these out (repeatable): a name (*.db) or a path (System_Backups)
        --checksum          read files whole to compare them, those at the same path too (hours on
                            a big library; default: size, and three pieces of files moved or renamed)
        --report FILE       write the full list as a table (TSV), outside both folders
        --parallel N        files copied at the same time (default 4)
        --json              print the plan (and what was done) as JSON on stdout, errors too
        --progress          one JSON line on stderr every 2 s while copying
  replica sync --plan <plan.json|-> [--apply] [--parallel N] [--json] [--progress]
      Carry out a plan that --json printed, as a script or a person left it: nothing is compared again.
      Without --apply: only check the file.
  replica sync schema       the JSON Schema of a plan

  Saved syncs, the ones in the app's SYNC. They remember the last sync, and so tell a file removed or
  changed on one side from one that was never copied. NAME is a name or an id.
  replica sync save <NAME> <folder A> <folder B> [the options above]    save one, or change it
  replica sync save --task <task.json|->     the same from JSON: every setting (rules, schedule, archive…)
  replica sync list [--json] | show <NAME>   the saved ones | one of them as JSON, to edit and save back
  replica sync run <NAME> [--apply] [--remove-limit N] [--json] [--progress]
      What needs a decision is left out. Refused if it would remove more than its limit (default 50).
  replica sync propose <NAME> <plan.json|-> [--note TEXT] [--json]
      Leave a plan in the app's SYNC, where somebody looks at it, changes it and presses Sync. Nothing is
      done before that. Every file it names must be there, as the plan says; it replaces the one that waits.
  replica sync proposal <NAME> [--json] | withdraw <NAME>   the plan that waits and the last run | take it away
  replica sync check <NAME> | check <A> <B> [--json]    read both sides whole and compare; changes nothing
  replica sync archive <NAME> [--find TEXT] [--json]    files replaced or removed
  replica sync restore <NAME> <archive id> [--to original | other | FOLDER]
  replica sync forget <NAME>   delete the saved sync; its folders and archives are not touched
      Exit status: 0 compared or done, 1 a file failed (check: not the same), 2 refused and nothing
      was done, 4 stopped.
"""

/// Whether a plan waits in the app, and what the last run did.
private struct ProposalAnswer: Encodable {
    var waiting: Bool, id: String?, made: Date?, note: String?, lines: Int?, lastRun: SyncRecord?
    init(_ p: SyncProposal?, _ r: SyncRecord?) { waiting = p != nil; id = p?.id; made = p?.made; note = p?.note; lines = p?.lines; lastRun = r }
}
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
    if let r = try savedSync(a) { return r }
    let known: Set<String> = ["--apply", "--only", "--mirror", "--folders-from", "--two-versions", "--names-from", "--copy-similar", "--ignore", "--checksum", "--report", "--parallel", "--json", "--progress", "--plan"]
    if let odd = a.flags.union(a.options.keys).subtracting(known).sorted().first { throw UsageError("sync does not take \(odd)") }
    let given = a.value("--plan")
    if given != nil {
        if let odd = a.flags.union(a.options.keys).subtracting(["--plan", "--apply", "--parallel", "--json", "--progress"]).sorted().first {
            throw UsageError("sync --plan does not take \(odd): the plan says what is done")
        }
        guard a.positional.isEmpty else { throw UsageError("sync --plan takes no folder: the plan names them") }
    } else { guard a.positional.count == 2 else { throw UsageError("sync needs two folders, or --plan FILE") } }
    func folder(_ p: String) -> URL { syncFolder(p) }
    let options = try syncOptions(a)
    let parallel = a.value("--parallel").map { Int($0) } ?? 4
    guard let parallel, (1...32).contains(parallel) else { throw UsageError("--parallel takes 1 to 32") }

    var document: SyncDocument?
    if let given {
        let data: Data
        do { data = given == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: folder(given)) }
        catch { throw UsageError("\(given) cannot be read: \(error.localizedDescription)") }
        document = try SyncDocument(json: data)
    }
    // A plan of a saved sync keeps that one's last known state up to date.
    var job: SyncJob?
    if let id = document?.task {
        let task = try SyncStore(root: SyncStore.defaultRoot).task(id)
        let its = try SyncJob(task, SyncStore(root: SyncStore.defaultRoot))
        guard its.run.a.path == document?.a, its.run.b.path == document?.b else { throw UsageError("the plan is not of the folders that “\(task.name)” has now") }
        job = its
    }
    let run = try job?.run ?? SyncRun(a: folder(document?.a ?? a.positional[0]), b: folder(document?.b ?? a.positional[1]))
    let reportURL = a.value("--report").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    if let r = reportURL, run.contains(r.deletingLastPathComponent()) { throw UsageError("--report must be outside the two folders") }

    let stops = SignalStops(quitting: "Quitting now.") { _ in stderr("\nStopping…"); run.cancel() }
    defer { stops.cancel() }
    let json = a.flags.contains("--json")
    var plan: SyncPlan, done = 0
    if let d = document { (plan, done) = run.remaining(d.plan) }
    else {
        stderr("Comparing \(t(run.a.path)) (A) and \(t(run.b.path)) (B)…")
        showLooking(run)
        plan = try run.plan(options, ignore: a.options["--ignore"] ?? [])
        document = SyncDocument(plan, a: run.a, b: run.b)
    }
    guard var document else { return 1 }
    if let r = reportURL { try syncTable(document).write(to: r, atomically: true, encoding: .utf8) }
    if !json {
        if given == nil { printSync(plan, reportURL) }
        else { print("\(plan.moves.count) to move, \(plan.copies.count) to copy, \(plan.replaces.count) to replace, \(plan.removes.count) to remove (\(ByteCount.format(plan.bytes(from: .a) + plan.bytes(from: .b)))), \(done) already done.") }
    }
    guard a.flags.contains("--apply") else {
        if json { print(try document.json()) } else { print("\nNothing was written. Add --apply to do it.") }
        return 0
    }
    let line = SyncLine(plan, json: a.flags.contains("--progress"))
    var manner = job?.task.manner ?? SyncRun.Manner()
    if a.value("--parallel") != nil { manner.parallel = parallel }
    let o = try job?.apply(plan) { bytes, files in line.show(bytes, files) } ?? run.apply(plan, manner) { bytes, files in line.show(bytes, files) }
    line.end()
    return try finish(o, &document, done, json)
}

/// Says what was done. The exit status.
private func finish(_ o: SyncRun.Outcome, _ document: inout SyncDocument, _ done: Int, _ json: Bool) throws -> Int32 {
    if json {
        document.result = .init(o, alreadyDone: done)
        print(try document.json())
    } else {
        print("\nDone: \(o.copied) copied and read back, \(o.replaced) replaced (\(ByteCount.format(o.bytes))), \(o.moved) moved, \(o.removed) removed, \(o.failures.count) failed\(o.stopped ? "; stopped before the end, run it again to go on" : "").")
        for f in o.failures { print("  ✗ \(f.side.rawValue.uppercased()): \(t(f.path)): \(t(f.detail))") }
    }
    return o.stopped ? 4 : o.failures.isEmpty ? 0 : 1
}

private func syncFolder(_ p: String) -> URL { URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true) }

private func syncOptions(_ a: Args) throws -> SyncOptions {
    var o = SyncOptions()
    func side(_ flag: String) throws -> SyncSide? {
        guard let v = a.value(flag) else { return nil }
        guard let s = SyncSide(rawValue: v) else { throw UsageError("\(flag) takes a or b") }
        return s
    }
    if let v = a.value("--only") {
        guard let s = ["a-to-b": SyncSide.a, "b-to-a": .b][v] else { throw UsageError("--only takes a-to-b or b-to-a") }
        o.only = s
    }
    o.mirror = try side("--mirror")
    o.foldersFrom = try side("--folders-from")
    if let n = try side("--names-from") {
        guard o.foldersFrom == nil else { throw UsageError("--names-from arranges the folders too: leave --folders-from out") }
        o.namesFrom = n
    }
    if o.mirror != nil, o.only != nil || o.foldersFrom != nil { throw UsageError("--mirror says it all: leave --only, --folders-from and --names-from out") }
    if let v = a.value("--two-versions") {
        guard let b = SyncOptions.Both(rawValue: v) else { throw UsageError("--two-versions takes ask, newer, a or b") }
        o.changedBoth = b
    }
    o.copySimilar = a.flags.contains("--copy-similar")
    o.checkSame = a.flags.contains("--checksum")
    if let p = o.problem { throw UsageError(p) }
    return o
}

// MARK: - Saved syncs

/// `replica sync save | list | show | run | propose | proposal | withdraw | check | archive | restore | forget`. Nil: none of them.
private func savedSync(_ a: Args) throws -> Int32? {
    let words = a.positional, json = a.flags.contains("--json"), store = SyncStore(root: SyncStore.defaultRoot)
    guard let verb = words.first, ["save", "list", "show", "run", "propose", "proposal", "withdraw", "check", "archive", "restore", "forget"].contains(verb) else { return nil }
    func only(_ allowed: Set<String>, _ counts: ClosedRange<Int>) throws {
        if let odd = a.flags.union(a.options.keys).subtracting(allowed).sorted().first { throw UsageError("sync \(verb) does not take \(odd)") }
        guard counts.contains(words.count - 1) else { throw UsageError("sync \(verb): see replica help") }
    }
    func count(_ flag: String, _ range: ClosedRange<Int>) throws -> Int? {
        guard let v = a.value(flag) else { return nil }
        guard let n = Int(v), range.contains(n) else { throw UsageError("\(flag) takes \(range.lowerBound) to \(range.upperBound)") }
        return n
    }
    func stopping<T>(_ cancel: @escaping () -> Void, _ work: () throws -> T) rethrows -> T {
        let stops = SignalStops(quitting: "Quitting now.") { _ in stderr("\nStopping…"); cancel() }
        defer { stops.cancel() }
        return try work()
    }
    switch verb {
    case "save":
        let shared: Set<String> = ["--only", "--mirror", "--folders-from", "--names-from", "--two-versions", "--copy-similar", "--ignore", "--checksum", "--parallel", "--json"]
        var task: SyncTask
        if let file = a.value("--task") {
            try only(["--task", "--json"], 0...0)
            let data: Data
            do { data = file == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: syncFolder(file)) }
            catch { throw UsageError("\(file) cannot be read: \(error.localizedDescription)") }
            task = try SyncTask(json: data)
        } else {
            try only(shared, 3...3)
            let existing = store.tasks().contains { $0.name.caseInsensitiveCompare(words[1]) == .orderedSame }
            task = existing ? try store.task(words[1]) : SyncTask(name: words[1])
            task.a = syncFolder(words[2]).path; task.b = syncFolder(words[3]).path
            let o = try syncOptions(a)
            task.direction = o.mirror == .a ? .mirrorA : o.mirror == .b ? .mirrorB : o.only == .a ? .aToB : o.only == .b ? .bToA : .twoWay
            task.structure = o.foldersFrom == .a ? .asA : o.foldersFrom == .b ? .asB : .keep
            task.sameNames = o.sameNames; task.copySimilar = o.copySimilar; task.readWhole = o.checkSame; task.changedBoth = o.changedBoth
            task.filter.leaveOut = a.options["--ignore"] ?? []
            task.manner.parallel = try count("--parallel", 1...32) ?? task.manner.parallel
        }
        if !task.problems.isEmpty { throw UsageError(task.problems.joined(separator: "; ")) }
        try store.save(task)
        print(json ? try SyncStore.text(task) : "Saved: \(t(task.name)) (\(task.id)). Compare: replica sync run \(task.id)")
        return 0
    case "list":
        try only(["--json"], 0...0)
        let all = store.tasks()
        if json { print(try SyncStore.text(all)); return 0 }
        if all.isEmpty { print("No saved sync.") }
        for x in all {
            print("\(t(x.name))  [\(x.direction.rawValue)]  \(x.id)\n  A  \(t(x.a))\n  B  \(t(x.b))")
            if let r = store.runs(x.id).first { print("  last: \(syncDate(r.end)), \(r.summary)") }
            if let p = store.proposal(x) { print("  plan to look at in the app: \(p.lines) \(p.lines == 1 ? "line" : "lines"), \(syncDate(p.made))") }
            if let n = x.schedule.next(after: Date()) { print("  next: \(syncDate(n)), while AlphaReplica is open") }
        }
        return 0
    case "show":
        try only(["--json"], 1...1)
        print(try SyncStore.text(store.task(words[1]))); return 0
    case "forget":
        try only([], 1...1)
        let x = try store.task(words[1])
        let held = try store.lock(x.id)                         // not while it runs
        try withExtendedLifetime(held) { try store.remove(x.id) }
        print("\(t(x.name)) is forgotten. Its folders were not touched."); return 0
    case "propose":
        try only(["--note", "--json"], 2...2)
        let x = try store.task(words[1]), data: Data
        do { data = words[2] == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: syncFolder(words[2])) }
        catch { throw UsageError("\(words[2]) cannot be read: \(error.localizedDescription)") }
        let p = try store.propose(SyncDocument(json: data), x, note: a.value("--note") ?? "")
        if json { print(try SyncStore.text(ProposalAnswer(p, nil))) }
        else { print("\(p.lines == 1 ? "1 line waits" : "\(p.lines) lines wait") in the app, under SYNC › \(t(x.name)). Nothing is done until somebody presses Sync there.") }
        return 0
    case "proposal":
        try only(["--json"], 1...1)
        let x = try store.task(words[1]), answer = ProposalAnswer(store.proposal(x), store.runs(x.id).first)
        if json { print(try SyncStore.text(answer)); return 0 }
        print(answer.waiting ? "\(answer.lines == 1 ? "1 line waits" : "\(answer.lines ?? 0) lines wait") in the app since \(syncDate(answer.made ?? Date()))." : "No plan waits.")
        if let r = answer.lastRun { print("Last run: \(syncDate(r.end)), \(r.summary)") }
        return 0
    case "withdraw":
        try only([], 1...1)
        print(try store.withdraw(store.task(words[1]).id) ? "The plan is taken away. No file was touched." : "No plan waits."); return 0
    case "run":
        try only(["--apply", "--remove-limit", "--json", "--progress"], 1...1)
        var task = try store.task(words[1])
        if let n = try count("--remove-limit", 0...Int(Int32.max)) { task.removeLimit = n }
        let job = try SyncJob(task, store)
        showLooking(job.run)
        return try stopping(job.cancel) {
            stderr("Comparing \(t(job.run.a.path)) (A) and \(t(job.run.b.path)) (B)…")
            guard a.flags.contains("--apply") else {
                let plan = try job.compare()
                if json { print(try job.document(plan).json()) } else { printSync(plan, nil); print("\nNothing was written. Add --apply to do it.") }
                return 0
            }
            let line = SyncLine(SyncPlan(), json: a.flags.contains("--progress"))
            let (plan, o) = try job.unattended(planned: { p in
                if !json { printSync(p, nil) }
                line.expect(p)
            }, progress: { bytes, files in line.show(bytes, files) })
            line.end()
            var d = job.document(plan)
            return try finish(o, &d, 0, json)
        }
    case "check":
        try only(["--json"], 1...2)
        let c: SyncRun.Check
        if words.count == 2 {
            let job = try SyncJob(store.task(words[1]), store)
            c = try stopping(job.cancel) { try job.check() }
        } else {
            let run = try SyncRun(a: syncFolder(words[1]), b: syncFolder(words[2]))
            c = try stopping(run.cancel) { run.check(try run.plan()) }
        }
        if json { print(try SyncStore.text(c)) } else {
            print("\(c.files) files read on both sides (\(ByteCount.format(c.bytes))): \(c.different.count) not the same, \(c.unreadable.count) could not be read\(c.stopped ? "; stopped before the end" : "").")
            for p in c.different { print("  ✗ not the same: \(t(p))") }
            for p in c.unreadable { print("  ✗ could not be read: \(t(p))") }
            if c.notOnBoth > 0 { print("\(c.notOnBoth) files are not the same on both sides by name, size or date: replica sync shows them.") }
        }
        return c.stopped ? 4 : c.isClean ? 0 : 1
    case "archive", "restore":
        try only(verb == "archive" ? ["--find", "--json"] : ["--to", "--json"], verb == "archive" ? 1...1 : 2...2)
        let task = try store.task(words[1]), run = try SyncRun(a: task.url(.a), b: task.url(.b))
        let all = [SyncSide.a, .b].flatMap { run.archive($0).list() }.sorted { $0.archived > $1.archived }
        func id(_ e: SyncArchive.Entry) -> String { e.side.rawValue + "/" + e.id }
        if verb == "restore" {
            guard let e = all.first(where: { id($0) == words[2] }) else { throw SyncError("nothing in the archive under “\(words[2])” (replica sync archive)") }
            let where_: SyncRun.Restore
            switch a.value("--to") ?? "original" {
            case "original": where_ = .whereItWas
            case "other": where_ = .otherSide
            case let p: where_ = .folder(syncFolder(p))
            }
            let held = try store.lock(task.id)
            let to = try withExtendedLifetime(held) { try run.restore(e, to: where_) }
            print(json ? try SyncStore.text(["restored": to.path]) : "Restored: \(t(to.path))"); return 0
        }
        let wanted = a.value("--find").map { f in all.filter { $0.path.localizedStandardContains(f) } } ?? all
        if json { print(try SyncStore.text(wanted.map { e -> SyncArchive.Entry in var x = e; x.id = id(e); return x })); return 0 }
        for e in wanted { print("\(syncDate(e.archived))  \(e.why.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0))  \(ByteCount.format(e.size))  \(t(id(e)))") }
        print("\(wanted.count) files, \(ByteCount.format(wanted.reduce(0) { $0 + $1.size }))"); return 0
    default: return nil
    }
}

private func syncDate(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f.string(from: d) }

/// The progress line on a terminal, or JSON lines for a program.
private final class SyncLine: @unchecked Sendable {
    private var total: UInt64 = 0, count = 0
    let json: Bool, tty = isatty(STDERR_FILENO) == 1
    private var last = Date.distantPast
    init(_ p: SyncPlan, json: Bool) { self.json = json; expect(p) }
    /// Before anything is copied.
    func expect(_ p: SyncPlan) { total = p.bytes(from: .a) + p.bytes(from: .b); count = p.copies.count + p.replaces.count }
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
    list("Moved", p.moves) { "\($0.side.rawValue.uppercased()): \(t($0.file.path)) → \(t($0.to))" }
    for side in [SyncSide.a, .b] {
        let to = side.other.rawValue.uppercased()
        list("Copied \(side.rawValue.uppercased()) → \(to), \(ByteCount.format(p.copies.filter { $0.from == side }.reduce(0) { $0 + $1.file.size }))", p.copies.filter { $0.from == side }) {
            t($0.file.path) + ($0.elsewhere ? "\n      into \(to): \(t($0.to))" : "")
        }
    }
    list("Replaced (the old one goes to the archive)", p.replaces) { "on \($0.from.other.rawValue.uppercased()): \(t($0.target.path)) (\(t($0.why)))" }
    list("Removed (to the archive)", p.removes) { "on \($0.side.rawValue.uppercased()): \(t($0.file.path)) (\(t($0.why)))" }
    list("Folders made", p.newFolders) { "on \($0.side.rawValue.uppercased()): \(t($0.path))" }
    list("Already on both sides, named or placed differently (not copied)", p.renamed) { "A: \(t($0.a.path))\n  B: \(t($0.b.path))" }
    list("Second copies of a file the other side has (not copied)", p.duplicates) {
        "\($0.side.rawValue.uppercased()): \(t($0.file.path))\n      as \($0.side.other.rawValue.uppercased()): \(t($0.like))"
    }
    list("TO DECIDE: two versions, neither copied", p.conflicts) {
        "A: \(t($0.a.path)) (\(ByteCount.format($0.a.size)))\n  B: \(t($0.b.path)) (\(ByteCount.format($0.b.size)))\n      \($0.why)"
    }
    list("TO DECIDE: on both sides at the last sync, now on one", p.gone) { "\($0.side.rawValue.uppercased()): \(t($0.file.path))\n      \(t($0.why))" }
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

/// In a terminal: where the comparison is, on one line that is written over.
private func showLooking(_ run: SyncRun) {
    guard isatty(STDERR_FILENO) == 1 else { return }
    let lock = NSLock(), last = LastTime()
    run.onLooking { l in
        lock.withLock {
            guard l.toRead > 0 && l.read == l.toRead || Date().timeIntervalSince(last.at) > 0.5 else { return }
            last.at = Date()
            let folder = !l.b.done ? "B: " + l.b.folder : !l.a.done ? "A: " + l.a.folder : ""
            let text = l.toRead > 0 ? "  \(l.read) of \(l.toRead) files read" : "  A \(l.a.files) files, B \(l.b.files) files  \(t(String(folder.suffix(50))))"
            FileHandle.standardError.write(Data(("\r\u{1B}[2K" + text + (l.toRead > 0 && l.read == l.toRead ? "\r\u{1B}[2K" : "")).utf8))
        }
    }
}
private final class LastTime: @unchecked Sendable { var at = Date.distantPast }
