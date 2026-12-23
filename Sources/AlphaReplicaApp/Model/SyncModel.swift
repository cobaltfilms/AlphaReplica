import Foundation
import SwiftUI
import ReplicaEngine
import ReplicaSync

/// One comparison, as SYNC shows it: the plan's lines and what was decided on each.
struct SyncSheet {
    /// Consecutive lines that say the same of files of one folder, shown as one.
    struct Group: Identifiable, Equatable { var id: Int { lines[0] }; var lines: [Int] }
    enum Show: Int, CaseIterable {
        case all, copiesToA, copiesToB, places, changes, questions
        var title: String { ["Everything", "Copies to A", "Copies to B", "Other name or place", "Replaced and removed", "To decide"][rawValue] }
        func takes(_ a: SyncDocument.Action) -> Bool {
            switch self {
            case .all: return true
            case .copiesToA: return a == .copyBToA
            case .copiesToB: return a == .copyAToB
            case .places: return [.renameOnA, .renameOnB, .namedDifferently, .secondCopy, .folderOnA, .folderOnB].contains(a)
            case .changes: return [.replaceOnA, .replaceOnB, .removeOnA, .removeOnB, .emptyFolderOnA, .emptyFolderOnB].contains(a)
            case .questions: return a.isQuestion
            }
        }
    }

    let document: SyncDocument
    let readOnly: SyncSide?
    let made: Date
    /// How long it took: one that was quick is made again when a setting changes.
    let took: TimeInterval
    /// Set when a script left this plan: it was not compared here.
    let proposal: SyncProposal?
    private(set) var groups: [Group] = []
    /// Line → the choice taken; absent: what the plan proposes.
    private(set) var chosen: [Int: Int] = [:]
    private(set) var toDecide = 0
    /// Lines ticked, to be given one choice together.
    var picked: Set<Int> = []

    /// A plan that a script left.
    init(_ p: SyncProposal, readOnly: SyncSide?) { self.init(p.document, readOnly: readOnly, took: .infinity, proposal: p) }
    init(_ d: SyncDocument, readOnly: SyncSide?, took: TimeInterval, proposal: SyncProposal? = nil) {
        document = d; self.readOnly = readOnly; made = Date(); self.took = took; self.proposal = proposal
        // Questions first, then what is written, then what is only told.
        func rank(_ a: SyncDocument.Action) -> Int { a.isQuestion ? 0 : a.isDone ? 1 : 2 }
        func folder(_ p: String?) -> String { p.flatMap { $0.lastIndex(of: "/").map { String(p![..<$0]) } } ?? "" }
        let order = d.items.indices.sorted { (rank(d.items[$0].action), $0) < (rank(d.items[$1].action), $1) }
        var last = ""
        for i in order {
            let x = d.items[i], key = [x.action.rawValue, folder(x.a), folder(x.b), x.why ?? ""].joined(separator: "\u{0}")
            if key == last { groups[groups.count - 1].lines.append(i) } else { groups.append(Group(lines: [i])); last = key }
        }
        groups = groups.flatMap { g in g.lines.count >= 4 ? [g] : g.lines.map { Group(lines: [$0]) } }
        toDecide = d.items.filter(\.action.isQuestion).count
    }

    func item(_ i: Int) -> SyncDocument.Item { document.items[i] }
    func choices(_ i: Int) -> [SyncChoice] { document.items[i].choices(readOnly: readOnly) }
    func choice(_ i: Int) -> SyncChoice { choices(i)[chosen[i] ?? 0] }
    mutating func choose(_ title: String, for lines: [Int]) {
        for i in lines {
            let all = choices(i)
            guard let n = all.firstIndex(where: { $0.title == title }) else { continue }
            let was = all[chosen[i] ?? 0].isQuestion
            chosen[i] = n == 0 ? nil : n
            toDecide += (all[n].isQuestion ? 1 : 0) - (was ? 1 : 0)
        }
    }
    /// Ticks these lines, or unticks them when all are.
    mutating func pick(_ lines: [Int]) { if picked.isSuperset(of: lines) { picked.subtract(lines) } else { picked.formUnion(lines) } }
    /// What the ticked lines can be given, and to how many of them, in the order the lines give it.
    var pickedChoices: [(title: String, count: Int)] {
        var titles: [String] = [], count: [String: Int] = [:]
        for i in picked.sorted() { for c in choices(i) { if count[c.title] == nil { titles.append(c.title) }; count[c.title, default: 0] += 1 } }
        return titles.map { ($0, count[$0]!) }
    }
    /// - Parameter text: several names are told apart by semicolons: a line with any of them is shown.
    func groups(_ show: Show, _ text: String) -> [Group] {
        let words = text.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard show != .all || !words.isEmpty else { return groups }
        return groups.compactMap { g in
            guard show.takes(item(g.lines[0]).action) else { return nil }
            guard !words.isEmpty else { return g }
            let l = g.lines.filter { i in [item(i).a, item(i).b].contains { p in p.map { p in words.contains { p.localizedStandardContains($0) } } == true } }
            return l.isEmpty ? nil : Group(lines: l)
        }
    }

    /// How many files the lines as decided take away; they go to the archive.
    var removals: Int { document.items.indices.reduce(0) { n, i in n + (chosen[i] == nil ? [document.items[i]] : choice(i).items).filter { [.removeOnA, .removeOnB].contains($0.action) }.count } }

    /// What is carried out: the lines as decided, checked like a script's.
    func decided() throws -> (document: SyncDocument, leave: [(a: String, b: String)], leaveOut: [String]) {
        var d = document, leave: [(a: String, b: String)] = [], out: [String] = []
        guard !chosen.isEmpty else { return (d, [], []) }
        d.items = d.items.indices.flatMap { i -> [SyncDocument.Item] in
            guard chosen[i] != nil else { return [d.items[i]] }
            let c = choice(i)
            if c.leave, let a = d.items[i].a, let b = d.items[i].b { leave.append((a, b)) }
            if let p = c.leaveOut { out.append(p) }
            return c.items
        }
        return (try SyncDocument(json: Data(d.json().utf8)), leave, out)
    }
}

/// The app's SYNC: the saved syncs (`SyncStore`, shared with the command line), their comparisons, and
/// the ones that run by themselves.
@MainActor
final class SyncModel: ObservableObject {
    enum Work: String { case comparing = "Comparing", copying = "Copying", checking = "Checking" }
    struct Progress: Equatable { var bytes: UInt64 = 0, total: UInt64 = 0, files = 0, count = 0, since = Date(), looking: SyncRun.Looking? }
    /// What is known of a sync beyond what is saved.
    struct Now {
        var work: Work?
        var progress = Progress()
        var sheet: SyncSheet?
        /// The settings changed since the comparison.
        var stale = false
        var message: String?
        var failed = false
        var failures: [SyncRun.Failure] = []
        var runs: [SyncRecord] = []
        var archive: [SyncArchive.Entry]?
        var there = (a: false, b: false)
        /// The plan a script left, on screen or not.
        var proposal: SyncProposal?
        fileprivate var proposalStamp: String?
        fileprivate var job: SyncJob?
    }

    @Published private(set) var tasks: [SyncTask] = []
    @Published var selected: String?
    @Published private(set) var now: [String: Now] = [:]
    @Published var show = SyncSheet.Show.all
    @Published var search = ""

    let store: SyncStore
    private unowned let app: OffloadModel
    private var timer: Timer?
    private var watchers: [String: (paths: [String], watchers: [FolderWatcher])] = [:]
    private var lastChange: [String: Date] = [:]
    private var launched = Date()
    private var launchDone: Set<String> = []
    private var bothThere: [String: Bool] = [:]
    /// Syncs waiting for their turn to run by themselves.
    private(set) var queue: [(id: String, check: Bool)] = []
    /// When one that could not run is tried again.
    private var notBefore: [String: Date] = [:]
    private var lastAsked: [String: Int] = [:]

    init(app: OffloadModel, store: SyncStore = SyncStore(root: SyncStore.defaultRoot)) {
        self.app = app; self.store = store
        reload()
        selected = tasks.first?.id
    }

    var task: SyncTask? { tasks.first { $0.id == selected } }
    func state(_ id: String) -> Now { now[id] ?? Now() }
    var isBusy: Bool { now.values.contains { $0.work != nil } }
    var busyText: String? {
        guard let (id, n) = now.first(where: { $0.value.work != nil }), let t = tasks.first(where: { $0.id == id }) else { return nil }
        return "\(n.work!.rawValue) \(t.name)"
    }
    private func update(_ id: String, _ change: (inout Now) -> Void) { var n = state(id); change(&n); now[id] = n }

    // MARK: The saved ones

    /// Also what the command line changed.
    func reload() {
        let all = store.tasks()
        if all != tasks { tasks = all }
        if selected.map({ id in !all.contains { $0.id == id } }) ?? true { selected = all.first?.id }
        for id in now.keys where !all.contains(where: { $0.id == id }) && now[id]?.work == nil { now[id] = nil }
        for t in all {
            let there = (a: Self.isThere(t.path(.a)), b: Self.isThere(t.path(.b))), runs = store.runs(t.id), n = state(t.id)
            let isNew = now[t.id] == nil
            if n.there != there || n.runs != runs || isNew { update(t.id) { $0.there = there; $0.runs = runs } }
            lookForProposal(t, quiet: isNew)
        }
    }

    /// Shows the plan a script left, unless a comparison is on screen: then a line says that it waits.
    private func lookForProposal(_ t: SyncTask, quiet: Bool) {
        let stamp = store.proposalStamp(t.id), n = state(t.id), readOnly = t.direction.readOnly
        if stamp != n.proposalStamp {
            let p = stamp == nil ? nil : store.proposal(t)
            update(t.id) { $0.proposal = p; $0.proposalStamp = stamp }
            if let p, !quiet { tell(t.id, "A plan is ready to look at: \(p.lines) \(p.lines == 1 ? "line" : "lines").", failure: false, always: false) }
        }
        guard n.work == nil else { return }
        let p = state(t.id).proposal, shown = n.sheet?.proposal
        if let shown, shown != p { update(t.id) { $0.sheet = nil; $0.failed = false; $0.message = p == nil ? "The plan that a script left was withdrawn." : "A newer plan took the place of the one that was here." } }
        if let p, state(t.id).sheet == nil { update(t.id) { $0.sheet = SyncSheet(p, readOnly: readOnly); $0.stale = false } }
    }
    func showProposal(_ id: String) {
        guard let t = tasks.first(where: { $0.id == id }), let p = state(id).proposal, state(id).work == nil else { return }
        update(id) { $0.sheet = SyncSheet(p, readOnly: t.direction.readOnly); $0.stale = false; $0.message = nil; $0.failed = false; $0.failures = [] }
    }
    func discardProposal(_ id: String) {
        guard let p = state(id).proposal, state(id).work == nil else { return }
        do { try store.withdraw(id, only: p.id) } catch { app.lastError = "The plan could not be taken away: \(error.localizedDescription)"; return }
        update(id) { $0.proposal = nil; $0.proposalStamp = nil; if $0.sheet?.proposal != nil { $0.sheet = nil } }
        reload()
    }
    private static func isThere(_ path: String) -> Bool {
        var dir: ObjCBool = false
        return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
    }

    func add(a: String = "", b: String = "") {
        func name(_ p: String) -> String { (p as NSString).lastPathComponent }
        var t = SyncTask(name: a.isEmpty ? "New sync" : b.isEmpty ? name(a) : "\(name(a)) and \(name(b))", a: a, b: b)
        t.schedule.enabled = false                                  // until someone says so
        save(t)
        selected = t.id
    }
    func save(_ t: SyncTask) {
        let old = tasks.first { $0.id == t.id }
        guard t != old else { return }
        do { try store.save(t) } catch { app.lastError = "The sync could not be saved: \(error.localizedDescription)"; return }
        if let i = tasks.firstIndex(where: { $0.id == t.id }) { tasks[i] = t } else { tasks.append(t) }
        // Only what changes the plan makes it old.
        if let old, old.options != t.options || old.filter != t.filter || old.a != t.a || old.b != t.b {
            let quick = (state(t.id).sheet?.took ?? 99) < 2 && old.a == t.a && old.b == t.b && t.problems.isEmpty
            let moved = old.a != t.a || old.b != t.b, left = state(t.id).sheet?.proposal
            update(t.id) {
                $0.message = nil
                // A plan that a script left does not come from these settings; which side is only read still counts.
                if let left { $0.sheet = SyncSheet(left, readOnly: t.direction.readOnly) } else { $0.stale = true }
                if moved { $0.sheet = nil; $0.archive = nil; $0.proposal = nil; $0.proposalStamp = nil }
            }
            if quick && state(t.id).work == nil { compare(t.id) }
        }
        reload()
    }
    func change(_ edit: (inout SyncTask) -> Void) { guard var t = task else { return }; edit(&t); save(t) }
    func remove(_ id: String) {
        guard state(id).work == nil else { return }
        do { try store.remove(id) } catch { app.lastError = "\(error)" }
        reload()
    }

    // MARK: Work

    /// Runs `body` away from the window, one at a time for a sync.
    private func start(_ id: String, _ work: Work, _ body: @escaping @Sendable (SyncJob) throws -> @MainActor (SyncModel) -> Void) {
        guard let t = tasks.first(where: { $0.id == id }), state(id).work == nil else { return }
        update(id) { $0.work = work; $0.progress = Progress(); $0.message = nil; $0.failed = false; $0.failures = [] }
        let store = self.store
        Task.detached(priority: .userInitiated) {
            // The Mac stays awake until it is done; the screen may sleep.
            let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Sync")
            defer { ProcessInfo.processInfo.endActivity(awake) }
            do {
                let job = try SyncJob(t, store), last = Ticker()
                job.run.onLooking { l in
                    guard last.due() || l.toRead > 0 && l.read == l.toRead else { return }
                    Task { @MainActor in if self.state(id).work != nil { self.update(id) { $0.progress.looking = l } } }
                }
                await MainActor.run { self.update(id) { $0.job = job } }
                let end = try body(job)
                await MainActor.run { self.finish(id); end(self) }
            } catch {
                await MainActor.run {
                    self.notBefore[id] = Date().addingTimeInterval(60)
                    self.finish(id)
                    self.update(id) { $0.message = "\(error)" == "\(CopyError.cancelled)" ? "Stopped." : "\(error)"; $0.failed = true }
                }
            }
        }
    }
    private func finish(_ id: String) {
        update(id) { $0.work = nil; $0.job = nil }
        reload()
        runQueue()
    }
    func stop(_ id: String) { now[id]?.job?.cancel() }
    func stopAll() { queue = []; now.values.forEach { $0.job?.cancel() } }

    private func progress(_ id: String, _ total: UInt64, _ count: Int) -> @Sendable (Int64, Int) -> Void {
        let last = Ticker()
        return { bytes, files in
            guard last.due() else { return }
            Task { @MainActor in self.update(id) { $0.progress.bytes = UInt64(max(0, bytes)); $0.progress.files = files; $0.progress.total = total; $0.progress.count = count } }
        }
    }

    func compare(_ id: String) {
        start(id, .comparing) { job in
            let began = Date(), plan = try job.compare(), d = job.document(plan)
            let sheet = SyncSheet(d, readOnly: job.task.direction.readOnly, took: Date().timeIntervalSince(began))
            return { m in m.update(id) { $0.sheet = sheet; $0.stale = false } }
        }
    }

    func pick(_ lines: [Int], _ id: String) { update(id) { $0.sheet?.pick(lines) } }
    func unpick(_ id: String) { update(id) { $0.sheet?.picked = [] } }
    func choose(_ title: String, _ lines: [Int], _ id: String) { update(id) { $0.sheet?.choose(title, for: lines) } }

    /// Carries out the plan shown, with its decisions.
    /// - Parameter made: the plan the person said yes to, when they were asked: not one that came meanwhile.
    func apply(_ id: String, made: Date? = nil) {
        guard let sheet = state(id).sheet, !state(id).stale, state(id).work == nil, made == nil || made == sheet.made else { return }
        let decided: (document: SyncDocument, leave: [(a: String, b: String)], leaveOut: [String])
        do { decided = try sheet.decided() }
        catch let e as SyncDocument.Refused {
            update(id) { $0.message = "Two decisions do not go together: \(e.problems.prefix(3).map(\.message).joined(separator: "; ")). Nothing was done."; $0.failed = true }
            return
        } catch { update(id) { $0.message = "\(error)"; $0.failed = true }; return }
        let plan = decided.document.plan, asked = sheet.toDecide, leave = decided.leave, out = decided.leaveOut
        let show = progress(id, plan.bytes(from: .a) + plan.bytes(from: .b), plan.copies.count + plan.replaces.count)
        start(id, .copying) { job in
            try job.leave(leave)
            let o = try sheet.proposal.map { try job.apply($0, decided.document, toDecide: asked, progress: show) } ?? job.apply(plan, toDecide: asked, progress: show)
            // What is left of a script's plan stays on screen, decisions included.
            let left = sheet.proposal != nil && (o.stopped || !o.failures.isEmpty)
            return { m in
                m.update(id) { $0.message = Self.said(o); $0.failed = !o.failures.isEmpty || o.stopped; $0.failures = o.failures; $0.sheet = left ? sheet : nil; $0.archive = nil }
                if !out.isEmpty, var t = m.tasks.first(where: { $0.id == id }) {
                    t.filter.leaveOut += out.map(SyncFilter.pattern).filter { !t.filter.leaveOut.contains($0) }
                    m.save(t)
                }
                // What is left to decide or failed shows again; a long comparison is made when asked.
                if !o.stopped, sheet.took < 30 { m.compareKeepingMessage(id) }
            }
        }
    }
    private func compareKeepingMessage(_ id: String) {
        let kept = state(id)
        compare(id)
        update(id) { $0.message = kept.message; $0.failed = kept.failed; $0.failures = kept.failures }
    }
    static func said(_ o: SyncRun.Outcome) -> String {
        var p: [String] = []
        for (n, w) in [(o.copied, "copied"), (o.replaced, "replaced"), (o.moved, "moved"), (o.removed, "removed")] where n > 0 { p.append("\(n) \(w)") }
        return (o.stopped ? "Stopped: " : "Done: ") + (p.isEmpty ? "nothing written" : p.joined(separator: ", ")) + (o.bytes > 0 ? ", \(ByteCount.format(o.bytes)) read back" : "")
            + (o.failures.isEmpty ? "." : ". \(o.failures.count) failed.")
    }

    func check(_ id: String) {
        let last = Ticker()
        start(id, .checking) { job in
            let c = try job.check { bytes, files in
                guard last.due() else { return }
                Task { @MainActor in self.update(id) { $0.progress.bytes = bytes; $0.progress.files = files } }
            }
            return { m in
                m.update(id) {
                    $0.failed = !c.isClean
                    $0.message = c.stopped ? "Check stopped." : c.isClean ? "All the same: \(c.files) files read on both sides, \(ByteCount.format(c.bytes))."
                        : "\(c.different.count) not the same, \(c.unreadable.count) could not be read."
                    $0.failures = c.different.map { .init(side: .a, path: $0, detail: "not the same on B") } + c.unreadable.map { .init(side: .a, path: $0, detail: "could not be read") }
                }
                m.tell(id, "Check: \(m.state(id).message ?? "")", failure: !c.isClean, always: true)
            }
        }
    }

    // MARK: Archive

    func loadArchive(_ id: String) {
        guard let t = tasks.first(where: { $0.id == id }) else { return }
        Task.detached(priority: .userInitiated) {
            let list = [SyncSide.a, .b].flatMap { SyncArchive(side: $0, root: t.url($0)).list() }.sorted { $0.archived > $1.archived }
            await MainActor.run { self.update(id) { $0.archive = list } }
        }
    }
    func restore(_ e: SyncArchive.Entry, _ id: String, to place: SyncRun.Restore) {
        start(id, .copying) { job in
            let to = try job.run.restore(e, to: place)
            return { m in
                m.update(id) { $0.message = "Restored: \(to.path)"; $0.stale = true }
                m.loadArchive(id)
            }
        }
    }

    // MARK: By themselves

    func startSchedules() {
        guard timer == nil else { return }
        launched = Date()
        for t in tasks { bothThere[t.id] = state(t.id).there.a && state(t.id).there.b }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
    }

    /// Every few seconds: what the disk says, then what is due.
    func tick(at date: Date = Date()) {
        reload()
        for t in tasks { watch(t) }
        for id in watchers.keys where !tasks.contains(where: { $0.id == id }) { watchers[id] = nil }
        for t in tasks {
            let id = t.id, n = state(id), both = n.there.a && n.there.b, s = t.schedule
            let appeared = both && bothThere[id] == false
            bothThere[id] = both
            guard both, n.work == nil, t.problems.isEmpty, !queue.contains(where: { $0.id == id }), date >= notBefore[id] ?? .distantPast else { continue }
            let syncs = n.runs.filter { $0.kind == .sync }, last = max(syncs.first?.start ?? t.created, scheduledSince[id] ?? .distantPast)
            var due = false
            if s.enabled {
                due = s.isDue(last: last, now: date)
                if s.whenBothAppear, appeared { due = true }
                if let m = s.afterLaunch, !launchDone.contains(id), date.timeIntervalSince(launched) >= Double(m) * 60 { launchDone.insert(id); due = true }
                if s.whenFilesChange, let c = lastChange[id], date.timeIntervalSince(c) >= Double(s.settle) { lastChange[id] = nil; due = true }
            }
            if due { queue.append((id, false)) }
            else if t.checkEvery > 0, s.enabled {
                let checked = n.runs.first { $0.kind == .check }?.start ?? t.created
                if date.timeIntervalSince(checked) >= Double(t.checkEvery) * 86400 { queue.append((id, true)) }
            }
        }
        runQueue()
    }
    /// A schedule just switched on starts from there, not from times gone by.
    private var scheduledSince: [String: Date] = [:]
    func setSchedule(_ on: Bool) {
        guard let id = selected else { return }
        if on { scheduledSince[id] = Date(); notBefore[id] = nil }
        change { $0.schedule.enabled = on }
    }

    /// From the menu bar: as it runs by itself, questions left out.
    func runNow(_ id: String) { if !queue.contains(where: { $0.id == id }) { queue.append((id, false)) }; runQueue() }

    /// One at a time: they often share a disk.
    private func runQueue() {
        guard !isBusy, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        if next.check { check(next.id); return }
        let id = next.id, last = Ticker()
        start(id, .copying) { job in
            do {
                let began = Date()
                let (plan, o) = try job.unattended(progress: { bytes, files in
                    guard last.due() else { return }
                    Task { @MainActor in self.update(id) { $0.progress.bytes = UInt64(max(0, bytes)); $0.progress.files = files } }
                })
                let sheet = plan.toDecide > 0 ? SyncSheet(job.document(plan), readOnly: job.task.direction.readOnly, took: Date().timeIntervalSince(began)) : nil
                return { m in
                    // The questions stay on screen; the rest of that plan is done.
                    m.update(id) { $0.sheet = sheet; $0.stale = sheet != nil; $0.message = Self.said(o); $0.failed = !o.failures.isEmpty; $0.failures = o.failures; $0.archive = nil }
                    // Files that fail fail again at once: not in a loop with "when files change".
                    m.notBefore[id] = Date().addingTimeInterval(o.failures.isEmpty ? 0 : 600)
                    let news = o.copied + o.replaced + o.moved + o.removed > 0 || !o.failures.isEmpty || (plan.toDecide > 0 && m.lastAsked[id] != plan.toDecide)
                    m.lastAsked[id] = plan.toDecide
                    if news { m.tell(id, Self.said(o) + (plan.toDecide > 0 ? " \(plan.toDecide) to decide." : ""), failure: !o.failures.isEmpty, always: false) }
                }
            } catch {
                let stopped = job.run.isCancelled
                return { m in
                    m.update(id) { $0.message = stopped ? "Stopped." : "\(error)"; $0.failed = true }
                    m.notBefore[id] = Date().addingTimeInterval(600)
                    if !stopped { m.tell(id, "\(error)", failure: true, always: true) }
                }
            }
        }
    }
    private func tell(_ id: String, _ body: String, failure: Bool, always: Bool) {
        guard let t = tasks.first(where: { $0.id == id }), t.notify || (failure && always) else { return }
        Notifier.post(title: "Sync: \(t.name)", body: body, failure: failure, settings: app.settings.notifications)
    }

    private func watch(_ t: SyncTask) {
        guard t.schedule.enabled, t.schedule.whenFilesChange, state(t.id).there.a, state(t.id).there.b else { watchers[t.id] = nil; return }
        let paths = [t.path(.a), t.path(.b)]
        if watchers[t.id]?.paths == paths { return }
        let id = t.id
        watchers[id] = (paths, paths.map { p in
            FolderWatcher(path: p) { [weak self] in
                // Also what a sync writes: one more comparison finds nothing to do, and misses nothing.
                MainActor.assumeIsolated { self?.lastChange[id] = Date() }
            }
        })
    }

    /// "Next: tonight, 02:00", or what it waits for.
    func whenText(_ t: SyncTask) -> String {
        let n = state(t.id), s = t.schedule
        if let w = n.work { return w.rawValue + "…" }
        var p: [String] = []
        if s.enabled {
            if let d = s.next(after: max(Date(), n.runs.first?.start ?? .distantPast)) { p.append("Next: \(Self.day.string(from: d))") }
            if s.whenFilesChange { p.append("When files change") }
            if s.whenBothAppear { p.append("When both are there") }
            if s.afterLaunch != nil { p.append("When AlphaReplica opens") }
        }
        if let r = n.runs.first { p.append("Last: \(Self.day.string(from: r.end))") }
        return p.isEmpty ? "By hand" : p.joined(separator: " · ")
    }
    static let day: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_GB"); f.doesRelativeDateFormatting = true; f.dateStyle = .short; f.timeStyle = .short; return f }()

    /// Snapshots: a sheet and runs that no disk made.
    func demo(_ id: String, _ d: SyncDocument, runs: [SyncRecord], archive: [SyncArchive.Entry]) {
        update(id) { $0.sheet = SyncSheet(d, readOnly: nil, took: 1); $0.runs = runs; $0.archive = archive; $0.there = (true, true) }
    }
}

/// True at most five times a second, from any thread.
final class Ticker: @unchecked Sendable {
    private var last = Date.distantPast
    private let lock = NSLock()
    func due() -> Bool { lock.withLock { let n = Date(); guard n.timeIntervalSince(last) > 0.2 else { return false }; last = n; return true } }
}
