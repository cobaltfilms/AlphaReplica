import Foundation
import ReplicaBatch
import ReplicaCockpit
import ReplicaEngine
import ReplicaKit

/// COPY › From Cockpit (docs/bridge.md § 13): the disks Cockpit hands over, the volume the operator
/// gives each, and what Cockpit is told while they are written. The copies are a batch as any other.
@MainActor
final class CockpitCopies: ObservableObject {
    @Published private(set) var waiting: [CockpitCopy] = []
    /// Why Cockpit's list cannot be read.
    @Published private(set) var problem: String?
    /// Cockpit has answered with its list: an empty one is said, so that nothing shown is not taken for a fault.
    @Published private(set) var linked = false
    /// The volume chosen for each disk (its path).
    @Published var picks: [String: String] = [:]
    /// Copies being checked or taken.
    @Published private(set) var busy: Set<String> = []
    /// Per copy: why it did not start.
    @Published private(set) var refusals: [String: [String]] = [:]
    /// Per copy: what the operator should read before starting it all the same.
    @Published private(set) var warnings: [String: [String]] = [:]
    /// Per copy: the share is not mounted here.
    @Published private(set) var unmounted: Set<String> = []

    private weak var model: OffloadModel?
    private let ledger: CockpitCopyLedger
    private var token: String?
    private var timer: Timer?
    private var listing = false, lastList = Date.distantPast
    /// Claims with a message under way, and when the next one may go.
    private var sending: Set<String> = [], pause: [String: (until: Date, step: TimeInterval)] = [:], lastProgress: [String: Date] = [:]

    /// For the self-test and snapshots: a stand-in for Cockpit, for the share and for the disks.
    var service: CockpitCopyService?
    var findSource: ((CockpitCopy.Source) -> URL?)?
    var volumes: [MountedVolume]?

    init(model: OffloadModel, folder: URL?) {
        self.model = model
        ledger = CockpitCopyLedger(url: folder?.appendingPathComponent("cockpit-copies.json"))
    }

    static let keychainAccount = "cockpit-copies-token"
    private var cockpit: CockpitCopyService? {
        if let service { return service }
        guard let text = model?.settings.preferences.cockpitCopiesURL, let u = SecureURL.acceptable(text) else { return nil }
        if token == nil { token = Keychain.get(Self.keychainAccount) ?? "" }
        return CockpitBridge(baseURL: u, token: token)
    }
    var isConfigured: Bool { service != nil || volumes != nil || !(model?.settings.preferences.cockpitCopiesURL ?? "").isEmpty }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        tick()
    }
    func settingsChanged() { token = nil; pause = [:]; waiting = []; problem = nil; linked = false; refresh() }

    // MARK: The list

    func refresh() {
        guard !listing else { return }
        guard let cockpit else {
            waiting = []; problem = isConfigured ? SecureURL.problem(model?.settings.preferences.cockpitCopiesURL ?? "") : nil
            return
        }
        listing = true; lastList = Date()
        Task {
            defer { listing = false }
            do { show(try await cockpit.copies()); problem = nil; linked = true }
            catch let r as CockpitBridge.Refusal where r.code == 404 || r.isUnauthorised { problem = "Cockpit does not know this Mac: check the address and the token in Settings › General." }
            catch let r as CockpitBridge.Refusal { problem = "Cockpit answered \(r.code): \(r.reason ?? "try again later")" }
            catch { problem = "Cockpit does not answer: \(error.localizedDescription)" }
        }
    }

    private func show(_ copies: [CockpitCopy]) {
        // Taken a moment ago: Cockpit's list may be the one before.
        let mine = Set(ledger.entries.flatMap { $0.disks.map(\.id) })
        waiting = copies.compactMap { c in
            var c = c
            c.disks.removeAll { mine.contains($0.id) }
            return c.disks.isEmpty ? nil : c
        }
        for d in waiting.flatMap(\.disks) where picks[d.id] == nil {
            guard let uuid = d.volumeUUID?.uppercased(), let v = choices.first(where: { Self.uuid($0.url) == uuid }) else { continue }
            picks[d.id] = v.url.path
        }
        let ids = Set(waiting.map(\.id))
        refusals = refusals.filter { ids.contains($0.key) }; warnings = warnings.filter { ids.contains($0.key) }; unmounted.formIntersection(ids)
    }

    /// Disks a copy may go to: those plugged into this Mac.
    var choices: [MountedVolume] { volumes ?? (model?.volumes ?? []).filter { !$0.isNetwork && !$0.isInternal } }

    func pick(_ path: String?, for disk: String, of copy: String) {
        picks[disk] = path
        refusals[copy] = nil; warnings[copy] = nil
    }
    func picked(_ c: CockpitCopy) -> [(disk: CockpitCopy.Disk, volume: MountedVolume)] {
        c.disks.compactMap { d in choices.first { $0.url.path == picks[d.id] }.map { (d, $0) } }
    }

    nonisolated static func uuid(_ u: URL) -> String? {
        try? URL(fileURLWithPath: u.path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString?.uppercased()
    }

    // MARK: Start

    /// Checks everything here first, then takes the disks in Cockpit, then copies. `anyway`: the
    /// operator has read the warnings.
    func begin(_ c: CockpitCopy, anyway: Bool = false) {
        guard let model, let store = model.batchStore, let cockpit, !busy.contains(c.id) else { return }
        let chosen = picked(c)
        guard !chosen.isEmpty else { return }
        refusals[c.id] = nil; warnings[c.id] = nil; unmounted.remove(c.id)
        guard Set(chosen.map(\.volume.url.path)).count == chosen.count else { refusals[c.id] = ["The same volume is chosen for two disks."]; return }
        let writing = Set(ledger.entries.flatMap(\.volumesInUse))
        if let v = chosen.first(where: { writing.contains($0.volume.url.path) }) {
            refusals[c.id] = ["\(v.volume.name) is already used by another Cockpit copy: finish it or remove it first."]; return
        }
        for (d, v) in chosen {
            if let expected = d.volumeUUID?.uppercased(), let here = Self.uuid(v.url), expected != here, !anyway {
                warnings[c.id, default: []].append("\(v.name) is not the disk Cockpit knows as \(d.shownName).")
            }
        }
        busy.insert(c.id)
        let earlier = warnings[c.id] ?? [], find = findSource ?? Self.mounted
        Task {
            defer { busy.remove(c.id) }
            let source = c.source, pairs = chosen.map { (id: $0.disk.id, path: $0.volume.url.path) }
            let looked: Result<(Batch, BatchPlan), Error>? = await Task.detached(priority: .userInitiated) {
                guard let root = find(source) else { return nil }
                return Result { let b = try c.batch(root: root, disks: pairs); return (b, BatchPlan.make(b)) }
            }.value
            guard let looked else {
                unmounted.insert(c.id)
                refusals[c.id] = ["\(source.share) is not mounted on this Mac."]
                return
            }
            let batch: Batch, plan: BatchPlan
            do { (batch, plan) = try looked.get() }
            catch { refusals[c.id] = (error as? BatchRefused)?.problems.map(\.description) ?? [error.localizedDescription]; return }
            guard plan.ok else { refusals[c.id] = plan.problems.map(\.description); return }
            let said = earlier + plan.jobs.flatMap(\.warnings)
            if !anyway && !said.isEmpty { warnings[c.id] = said; return }
            warnings[c.id] = nil

            // Recorded before it is asked: whatever happens next, these disks are given back or finished.
            var e = CockpitCopyLedger.Entry(copy: c.id, name: c.name, claim: UUID().uuidString.lowercased(), disks: chosen.map {
                .init(id: $0.disk.id, name: $0.disk.shownName, path: $0.volume.url.path, volume: $0.volume.name, volumeUUID: Self.uuid($0.volume.url))
            })
            guard ledger.set(e) else { refusals[c.id] = [ledger.problem ?? "The copy could not be recorded."]; ledger.remove(claim: e.claim); return }
            do {
                try await cockpit.claim(c.id, CockpitClaim(claim: e.claim, agent: .init(name: Host.current().localizedName ?? "Mac"),
                                                           disks: e.disks.map { .init(id: $0.id, volume: $0.volume, volumeUUID: $0.volumeUUID) }))
            } catch let r as CockpitBridge.Refusal where r.isAboutTheCopy {
                ledger.remove(claim: e.claim)
                refusals[c.id] = [r.reason ?? "Cockpit refused."]
                refresh()
                return
            } catch {
                // Perhaps taken, perhaps not: `tick` gives the disks back, for Cockpit to hand them over again.
                refusals[c.id] = ["Cockpit did not answer, nothing was copied: \((error as? CockpitBridge.Refusal)?.reason ?? error.localizedDescription)"]
                return
            }
            do { e.batch = try store.add(batch, plan: plan).id } catch {
                refusals[c.id] = ["The copy could not be prepared: \(error.localizedDescription)"]
                return
            }
            ledger.set(e)
            for d in e.disks { picks[d.id] = nil }
            show(waiting)
            model.syncBatches()
            if let id = e.batch { model.startBatch(id) }
        }
    }

    /// The share as mounted here. Its name in /Volumes says nothing (“WORK-1”), the server may be
    /// written another way: the folder Cockpit works in is what tells it.
    nonisolated static func mounted(_ s: CockpitCopy.Source) -> URL? {
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo_r_np(&buf, MNT_NOWAIT)
        guard n > 0, let b = buf else { return nil }
        defer { free(b) }
        func text<T>(_ t: T) -> String { withUnsafeBytes(of: t) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        for i in 0..<Int(n) where text(b[i].f_fstypename) == "smbfs" {
            let from = text(b[i].f_mntfromname).split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
            guard from.count > 1, from.dropFirst().joined(separator: "/").localizedCaseInsensitiveCompare(s.share) == .orderedSame else { continue }
            let root = s.root.split(separator: "/").reduce(URL(fileURLWithPath: text(b[i].f_mntonname), isDirectory: true)) { $0.appendingPathComponent(String($1), isDirectory: true) }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue { return root }
        }
        return nil
    }

    // MARK: Following the copies

    /// What must be true before a batch of Cockpit's goes on: each disk is still the one it was. Another
    /// one may have taken its name.
    func startProblems(batch: String) -> [BatchProblem] {
        guard let e = ledger.entries.first(where: { $0.batch == batch }) else { return [] }
        return e.disks.filter(\.isWriting).compactMap { d in
            guard let was = d.volumeUUID, let now = Self.uuid(URL(fileURLWithPath: d.path)), was != now else { return nil }
            return BatchProblem(field: "to", "\(d.path) is not the disk this copy began on (\(d.name)): plug that one in")
        }
    }

    func tick() {
        if Date().timeIntervalSince(lastList) > 30, isConfigured { refresh() }
        guard let model, let cockpit else { return }
        for before in ledger.entries where !busy.contains(before.copy) {
            var e = before
            let status = e.batch.flatMap { id in model.batches.first { $0.id == id }?.status ?? (try? model.batchStore?.saved(id)) }
            e.follow(status)
            if e != before { ledger.set(e) }
            if e.isOver { ledger.remove(claim: e.claim); lastProgress[e.claim] = nil; pause[e.claim] = nil; continue }
            guard !sending.contains(e.claim), (pause[e.claim]?.until ?? .distantPast) < Date() else { continue }
            let untold = e.untold
            if !untold.isEmpty { tell(untold, of: e, cockpit) }
            else if let status, !e.volumesInUse.isEmpty {
                // Not copying: still said now and then, which is also how a cancellation comes.
                guard status.state.isActive || Date().timeIntervalSince(lastProgress[e.claim] ?? .distantPast) > 60 else { continue }
                report(e, status, cockpit)
            }
        }
    }

    private func entry(_ claim: String) -> CockpitCopyLedger.Entry? { ledger.entries.first { $0.claim == claim } }
    private func later(_ claim: String) {
        let step = min((pause[claim]?.step ?? 2.5) * 2, 300)
        pause[claim] = (Date().addingTimeInterval(step), step)
    }

    private func tell(_ disks: [CockpitCopyLedger.Disk], of e: CockpitCopyLedger.Entry, _ cockpit: CockpitCopyService) {
        sending.insert(e.claim)
        let r = CockpitResult(claim: e.claim, disks: disks.compactMap { d in d.state.map { .init(id: d.id, state: $0, files: d.files, bytes: d.bytes, message: d.message) } })
        Task {
            defer { sending.remove(e.claim) }
            do { try await cockpit.result(e.copy, r); pause[e.claim] = nil }
            catch let refusal as CockpitBridge.Refusal where refusal.isAboutTheCopy {
                // Withdrawn, or never taken: Cockpit has nothing to do with it any more.
            } catch { later(e.claim); return }
            guard var now = entry(e.claim) else { return }
            for d in disks { if let i = now.disks.firstIndex(where: { $0.id == d.id }) { now.disks[i].told = d.state } }
            ledger.set(now)
        }
    }

    private func report(_ e: CockpitCopyLedger.Entry, _ s: BatchStatus, _ cockpit: CockpitCopyService) {
        sending.insert(e.claim)
        lastProgress[e.claim] = Date()
        var e = e
        e.seq += 1
        ledger.set(e)
        let p = CockpitProgress(claim: e.claim, seq: e.seq, disks: e.disks.filter(\.isWriting).map {
            let st = CockpitCopyLedger.Standing(s, disk: $0.path)
            return .init(id: $0.id, phase: st.phase, bytes: st.copied)
        })
        Task {
            defer { sending.remove(e.claim) }
            do {
                let stop = try await cockpit.progress(e.copy, p)
                pause[e.claim] = nil
                if !stop.isEmpty { drop(Set(stop), claim: e.claim) }
            } catch { later(e.claim) }          // the copy goes on without Cockpit
        }
    }

    /// Cockpit asked to stop these disks. The engine writes several disks at once: the batch is stopped,
    /// and one with what is left waits for the operator.
    private func drop(_ ids: Set<String>, claim: String) {
        guard let model, let store = model.batchStore, var e = entry(claim), let old = e.batch,
              let b = model.batches.first(where: { $0.id == old }) else { return }
        e.follow(b.status)
        let gone = e.disks.indices.filter { ids.contains(e.disks[$0].id) && e.disks[$0].isWriting }
        guard !gone.isEmpty else { return }
        for i in gone { e.disks[i].state = .stopped; e.disks[i].message = "Stopped from Cockpit." }
        model.removeBatch(old)
        var rest: Batch? = b.batch
        for d in e.disks where !d.isWriting { rest = rest?.without(disk: d.path) }
        if var rest {
            rest.note = "Stopped from Cockpit for \(gone.map { e.disks[$0].name }.joined(separator: ", ")). The other disks go on when you start them."
            var plan = b.plan
            plan.jobs = rest.jobs.compactMap { j in
                b.plan.jobs.first { $0.id == j.id }.map { p in
                    var p = p
                    p.destinations.removeAll { d in !j.destinations.contains { $0.path == d.path } }
                    return p
                }
            }
            plan.files = plan.jobs.reduce(0) { $0 + $1.files }; plan.bytes = plan.jobs.reduce(0) { $0 + $1.bytes }
            // Not written: the disks left are given back (`Entry.follow`).
            e.batch = try? store.add(rest, plan: plan).id
        }
        ledger.set(e)
        model.syncBatches()
    }

    // MARK: Tests and snapshots

    func demo(_ copies: [CockpitCopy], volumes: [MountedVolume], picks: [String: String]) {
        self.volumes = volumes; self.picks = picks; waiting = copies; linked = true
    }
    var record: [CockpitCopyLedger.Entry] { ledger.entries }
    func stopTimer() { timer?.invalidate(); timer = nil }
}
