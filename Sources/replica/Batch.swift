import Foundation
import ReplicaBatch
import ReplicaEngine

let batchUsage = """
replica batch — prepare copies in the AlphaReplica app, from a script or an AI agent

A batch is a JSON file listing copies. `add` checks it against the disks and puts it in the app, under
COPY, where nothing is copied until somebody starts it: the operator with its Start button, or `start`.

  replica batch schema                 the JSON Schema of the file (every key explained)
  replica batch example                a batch to start from
  replica batch check <file.json|->    every problem in it, files, bytes, free space; changes nothing
  replica batch add <file.json|->      check it, then prepare it in the app (opened if it is not running)
        --start                        and start it at once
        --no-open                      do not open the app: the batch appears when it is opened
  replica batch start <id>             start it, or go on with what is left of it (stopped, failed)
  replica batch status <id>            where it is
  replica batch stop <id>              stop its copies; what is copied is kept
  replica batch remove <id>            take it out of the app; nothing copied is deleted
  replica batch list                   newest first

  --json                 print JSON on stdout (errors too: {"error": …, "problems": […]})
  --wait                 with add --start, start and status: return once the batch is over (with
                         status, also waits for somebody to start it)
  --timeout SECONDS      with --wait: return after that time with status 5; ask again later
  --library DIR          another folder than the app's own (tests)

A batch never overwrites a different file and never deletes anything. Trust a copy when its job says
"sealed": true (every file read back, ASC MHL written).

Exit status: 0 done as asked · 1 failed · 2 the command or the batch is wrong, nothing was done ·
             with --wait: 1 a copy failed · 4 stopped, interrupted or removed · 5 not over yet
Guide: docs/scripting.md
"""

private struct BatchAnswer: Encodable { var error: String; var problems: [BatchProblem] }

func runBatch(_ a: Args) -> Int32 {
    let json = a.flags.contains("--json")
    func fail(_ message: String, _ problems: [BatchProblem] = [], code: Int32) -> Int32 {
        if json { print((try? BatchJSON.text(BatchAnswer(error: message, problems: problems))) ?? "{}") }
        else {
            stderr("replica: \(t(message))")
            for p in problems { stderr("  ✗ \(t(p.description))") }
        }
        return code
    }
    do { return try batchCommand(a, json: json) }
    catch let e as UsageError { return fail(e.description + " (see `replica batch help`)", code: 2) }
    catch let e as BatchRefused { return fail("the batch cannot be used; nothing was done", e.problems, code: 2) }
    catch let e as BatchError {
        if case .unknown = e { return fail(e.description, code: 2) }
        return fail(e.description, code: 1)
    }
    catch { return fail("\(error)", code: 1) }
}

private func batchCommand(_ a: Args, json: Bool) throws -> Int32 {
    let sub = a.positional.first ?? "help"
    if a.flags.contains("--help") || sub == "help" { print(batchUsage); return 0 }
    // An option that is not known is refused, not ignored: a program must not believe it was obeyed.
    let allowed: [String: Set<String>] = [
        "schema": [], "example": [], "check": [], "add": ["--start", "--no-open", "--wait", "--timeout", "--library"],
        "start": ["--wait", "--timeout", "--library"], "status": ["--wait", "--timeout", "--library"],
        "stop": ["--library"], "remove": ["--library"], "list": ["--library"],
    ]
    guard let known = allowed[sub] else { throw UsageError("unknown command batch \(sub)") }
    for o in a.flags.union(a.options.keys).sorted() where o != "--json" && !known.contains(o) { throw UsageError("batch \(sub) does not take \(o)") }
    let takesArgument = !["schema", "example", "list"].contains(sub)
    guard a.positional.count == (takesArgument ? 2 : 1) else {
        throw UsageError(takesArgument ? "batch \(sub) takes one \(sub == "check" || sub == "add" ? "file (or - for the standard input)" : "batch id")" : "batch \(sub) takes no argument")
    }
    let wait = a.flags.contains("--wait")
    var deadline: Date?
    if let s = a.value("--timeout") {
        guard wait, let n = Double(s), n > 0, n.isFinite else { throw UsageError("--timeout takes a number of seconds, with --wait") }
        deadline = Date().addingTimeInterval(n)
    }
    let own = a.value("--library").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    let store = BatchStore(root: own ?? BatchStore.defaultRoot)

    func manifest() throws -> Batch {
        let p = a.positional[1]
        let data = p == "-" ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: (p as NSString).expandingTildeInPath))
        return try Batch(manifest: data)
    }
    func show(_ s: BatchStatus) throws { if json { print(try BatchJSON.text(s)) } else { printStatus(s) } }
    /// Until the batch is over (or, `started` false, until somebody starts it and it is).
    func waitOver(_ id: String, started: Bool) throws -> Int32 {
        while true {
            let s = try store.status(id)
            let waiting = s.state.isActive || (!started && s.state == .prepared)
            if !waiting || deadline.map({ Date() >= $0 }) == true { try show(s); return s.exitCode }
            usleep(500_000)
        }
    }
    func start(_ id: String) throws -> Int32 {
        let s = try store.status(id)
        guard s.state.canStart else {
            throw BatchError.refused(s.state.isActive ? "batch \(id) is already running" : "batch \(id) is \(s.state.rawValue): prepare a new one")
        }
        try openApp(store, own: own != nil)
        try store.ask(.start, id)
        try obeyed(store, .start, id)
        if wait { return try waitOver(id, started: true) }
        // Its answer to the check that comes first; a large source can take longer than this.
        for _ in 0..<60 where try store.status(id).state == .checking { usleep(500_000) }
        let now = try store.status(id)
        try show(now)
        return now.state == .prepared || !now.problems.isEmpty ? 1 : 0
    }

    switch sub {
    case "schema":
        print(String(decoding: try JSONSerialization.data(withJSONObject: Batch.schema, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
        return 0
    case "example":
        print(Batch.example); return 0
    case "check":
        let p = BatchPlan.make(try manifest())
        if json { print(try BatchJSON.text(p)) } else { printPlan(p) }
        return p.ok ? 0 : 2
    case "add":
        let b = try manifest()
        let p = BatchPlan.make(b)
        guard p.ok else { throw BatchRefused(p.problems) }
        let s = try store.add(b, plan: p)
        if a.flags.contains("--start") {
            if !json { stderr("batch \(s.id)") }
            // Kept if it cannot be started: it is in the app, and `start` can be asked again.
            do { return try start(s.id) } catch let e as BatchError { throw BatchError.refused("batch \(s.id) is prepared but not started: \(e)") }
        }
        if !json { printPlan(p) }
        if !a.flags.contains("--no-open") {
            do { try openApp(store, own: own != nil) } catch { stderr("replica: \(t("\(error)"))") }
        }
        if wait { if !json { stderr("batch \(s.id)") }; return try waitOver(s.id, started: false) }
        try show(try store.status(s.id))
        return 0
    case "start": return try start(a.positional[1])
    case "status":
        if wait { return try waitOver(a.positional[1], started: false) }
        try show(try store.status(a.positional[1]))
        return 0
    case "stop":
        let id = a.positional[1]
        if try store.status(id).state.isActive {
            try store.ask(.stop, id)
            try obeyed(store, .stop, id)
            // The engine ends the piece it is writing first.
            for _ in 0..<60 where try store.status(id).state.isActive { usleep(500_000) }
        }
        let s = try store.status(id)
        try show(s)
        return s.state.isActive ? 1 : 0
    case "remove":
        let id = a.positional[1]
        var s = try store.status(id)
        if !s.state.isOver {
            if store.appIsRunning { try store.ask(.remove, id); try obeyed(store, .remove, id) }
            else { s.state = .removed; try store.save(s) }
        }
        try show(try store.status(id))
        return 0
    default:   // list
        let all = store.list()
        if json { print(try BatchJSON.text(all)) }
        else if all.isEmpty { print("no batch") }
        else { for s in all { print("\(s.id)  \(s.state.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) \(s.jobs.count) jobs  \(t(s.name))") } }
        return 0
    }
}

/// The app has taken the request away; else the request is withdrawn, never left to surprise somebody later.
private func obeyed(_ store: BatchStore, _ r: BatchStore.Request, _ id: String) throws {
    for _ in 0..<150 {
        if !store.isAsked(r, id) { return }
        usleep(100_000)
    }
    store.clear(r, id)
    throw BatchError.refused("AlphaReplica did not answer within 15 s: \(r.rawValue) was not done")
}

/// Opens AlphaReplica behind the other windows when it is not running, and waits for it.
private func openApp(_ store: BatchStore, own: Bool) throws {
    if store.appIsRunning { return }
    guard !own else { throw BatchError.refused("no AlphaReplica answers for \(store.root.path)") }
    // The app this tool ships in, else the installed one.
    var app = Bundle.main.executableURL?.resolvingSymlinksInPath()
    for _ in 0..<3 { app?.deleteLastPathComponent() }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = app?.pathExtension == "app" ? ["-g", app!.path] : ["-g", "-b", "be.cobaltfilms.alphareplica"]
    p.standardError = FileHandle.nullDevice
    try p.run(); p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw BatchError.refused("AlphaReplica could not be opened on this Mac: open it, the batch is there") }
    for _ in 0..<200 {
        if store.appIsRunning { return }
        usleep(100_000)
    }
    throw BatchError.refused("AlphaReplica does not answer. If it is open, it is a version before batches (update it), or its window has not been opened yet")
}

private func printPlan(_ p: BatchPlan) {
    for j in p.jobs {
        print("\(t(j.id)): \(t(j.from))  \(j.files) files, \(ByteCount.format(j.bytes))  \(t(j.format))")
        for d in j.destinations {
            print("  → \(t(d.path))\(d.exists ? " (exists)" : "")  \(ByteCount.format(d.bytesToWrite)) to write" + (d.freeBytes.map { ", \(ByteCount.format($0)) free" } ?? ""))
        }
        for w in j.warnings { print("  ! \(t(w))") }
    }
    for x in p.problems { print("✗ \(t(x.description))") }
}

private func printStatus(_ s: BatchStatus) {
    print("batch \(s.id)  \(s.state.rawValue)\(s.sealed ? ", sealed" : "")  \(t(s.name))")
    for j in s.jobs {
        let where_ = [j.phase, j.percent.map { "\($0) %" }, j.bytesPerSecond.map { ByteCount.format(UInt64($0)) + "/s" }].compactMap { $0 }.joined(separator: " ")
        print("  \(j.state.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)) \(t(j.id))  \(j.files) files, \(ByteCount.format(j.bytes))  \(where_)")
        for d in j.destinations {
            print("    \(d.state.padding(toLength: 8, withPad: " ", startingAt: 0)) \(t(d.path))")
            for f in d.failures.prefix(5) { print("      ✗ \(t(f.path)): \(f.kind) — \(t(f.detail))") }
            if d.failureCount > 5 { print("      … \(d.failureCount - 5) more") }
        }
    }
    for p in s.problems { print("  ✗ \(t(p.description))") }
    if s.state == .prepared { print("  Waiting for Start in AlphaReplica › COPY, or `replica batch start \(s.id)`") }
}
