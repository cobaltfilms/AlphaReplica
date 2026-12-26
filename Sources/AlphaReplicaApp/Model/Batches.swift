import Foundation
import ReplicaBatch
import ReplicaEngine
import ReplicaKit

/// A batch prepared from the command line (`replica batch add`, docs/scripting.md), shown in COPY until
/// it is done or removed.
struct PreparedBatch: Identifiable, Equatable {
    var id: String { status.id }
    let batch: Batch
    var plan: BatchPlan
    var status: BatchStatus
}

/// The app's side of `BatchStore`: it shows what the command line left there, obeys its requests, and
/// writes where each batch is. The copies themselves are COPY's: same queue, checks and certificates.
extension OffloadModel {
    /// Looks at the store once a second: a request is obeyed at once, for the price of listing one folder.
    func startBatches(_ store: BatchStore) {
        batchStore = store
        syncBatches()
        batchTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.syncBatches() }
        }
    }

    func syncBatches() {
        guard let store = batchStore else { return }
        // One AlphaReplica answers for the batches, the first one opened.
        if batchPresence == nil { batchPresence = store.announce() }
        guard batchPresence != nil else { return }
        for id in store.ids() where !knownBatches.contains(id) {
            knownBatches.insert(id)
            guard var s = try? store.saved(id), !s.state.isOver, let b = try? store.batch(id), let p = try? store.plan(id) else { continue }
            if s.state.isActive { s.interrupt(); try? store.save(s) }          // the app quit while it ran
            batches.append(PreparedBatch(batch: b, plan: p, status: s))
        }
        for b in batches {
            // Removing or stopping wins over starting. A start is obeyed (its state written) before its
            // request goes, so that whoever waits for that finds the answer.
            if store.isAsked(.remove, b.id) { removeBatch(b.id); store.clear(.remove, b.id); store.clear(.start, b.id); continue }
            if store.isAsked(.stop, b.id) { stopBatch(b.id); store.clear(.stop, b.id); store.clear(.start, b.id); continue }
            if store.isAsked(.start, b.id) { startBatch(b.id); store.clear(.start, b.id) }
        }
        refreshBatches()
    }

    private func update(_ id: String, _ change: (inout BatchStatus) -> Void) {
        guard let i = batches.firstIndex(where: { $0.id == id }) else { return }
        var s = batches[i].status
        change(&s)
        guard s != batches[i].status else { return }
        batches[i].status = s
        do { try batchStore?.save(s) } catch { lastError = "The state of batch \(s.name.isEmpty ? s.id : s.name) could not be written: \(error.localizedDescription)" }
    }

    /// Starts a batch, or goes on with what is left of it. The disks are looked at again first: a card
    /// may have gone, a drive filled up, since it was prepared.
    func startBatch(_ id: String) {
        guard let b = batches.first(where: { $0.id == id }), b.status.state.canStart else { return }
        let before = b.status.state, left = b.status.remaining
        let wrongDisk = cockpitCopies.startProblems(batch: id)
        guard wrongDisk.isEmpty else { update(id) { $0.problems = wrongDisk }; return }
        update(id) { $0.state = .checking; $0.problems = [] }
        Task.detached(priority: .userInitiated) {
            let plan = BatchPlan.make(b.batch, only: left)
            let infos = Dictionary(uniqueKeysWithValues: b.batch.jobs.filter { left.contains($0.id) }.map { ($0.id, CardDetector.detect(root: $0.source)) })
            await MainActor.run {
                // Stopped or removed meanwhile.
                guard self.batches.first(where: { $0.id == id })?.status.state == .checking else { return }
                let problems = plan.problems + self.clashes(b, only: left)
                guard problems.isEmpty else {
                    self.update(id) { $0.state = before; $0.problems = problems }
                    return
                }
                self.enqueue(b, only: left, infos: infos)
            }
        }
    }

    /// Copies going on in the app that write where this batch would, or inside what it reads.
    private func clashes(_ b: PreparedBatch, only: Set<String>) -> [BatchProblem] {
        let busy = jobs.filter(\.isActive).flatMap { j in j.spec.destinations.map { (label: j.label, key: BatchPlan.key($0)) } }
        return b.batch.jobs.filter { only.contains($0.id) }.flatMap { j -> [BatchProblem] in
            let source = BatchPlan.key(j.source)
            return j.destinations.compactMap { d in
                let k = BatchPlan.key(d)
                return busy.first { BatchPlan.overlap($0.key, k) }.map { BatchProblem(job: j.id, field: "to", "\(d.path) is being written by the copy of \($0.label): start the batch once it is done") }
            } + (busy.first { BatchPlan.overlap($0.key, source) }.map { [BatchProblem(job: j.id, field: "from", "the copy of \($0.label) is writing there: start the batch once it is done")] } ?? [])
        }
    }

    private func enqueue(_ b: PreparedBatch, only: Set<String>, infos: [String: CardInfo]) {
        for j in b.batch.jobs where only.contains(j.id) {
            guard let journalID = b.status.jobs.first(where: { $0.id == j.id })?.journalID else { continue }
            // Stopped or failed earlier, and still listed: Resume / Try again.
            if let earlier = jobs.first(where: { $0.spec.id == journalID }) {
                if !earlier.isActive { resume(earlier) }
                continue
            }
            var o = settings.copyPreset.copyOptions(authors: author(for: .copy).map { [$0] } ?? [])
            if let h = j.hash, !h.isEmpty { o.algorithms = h }
            if let v = j.verify { o.verification = v }
            if let r = j.rereadSource { o.rereadSource = r }
            o.incremental = j.incremental
            o.extraIgnorePatterns = j.ignore
            o.readAhead(from: j.source)
            let spec = CopyJobSpec(id: journalID, source: j.source, destinations: j.destinations, options: o, include: j.include)
            // A source id of its own: a card also listed in OFFLOAD is never shown as sealed, nor ejected,
            // because a batch copied it (perhaps in part, or elsewhere).
            let job = TransferJob(sourceID: "batch:\(b.id)/\(j.id)", label: j.shownLabel, info: infos[j.id] ?? CardDetector.detect(root: j.source), spec: spec,
                                  destinationIDs: j.to.map { destination(holding: $0)?.id ?? UUID() }, mode: .copy)
            job.preset = settings.copyPreset
            job.waitsFor = Set((j.after ?? []).compactMap { id in b.status.jobs.first { $0.id == id }?.journalID })
            job.append("Batch “\(b.status.name.isEmpty ? b.id : b.status.name)”, \(j.id): \(j.from) → \(j.destinations.map(\.path).joined(separator: ", "))")
            if let n = j.include?.count { job.append("Only \(n) file\(n == 1 ? "" : "s") or folder\(n == 1 ? "" : "s") of the source, as the batch says") }
            jobs.insert(job, at: 0)
        }
        update(b.id) { s in
            s.started = s.started ?? Date()
            s.finished = nil
            for i in s.jobs.indices where only.contains(s.jobs[i].id) { s.jobs[i].state = .queued }
            s.settle()
        }
        resumeQueue()
        refreshBatches()
    }

    /// The configured destination a folder is in, for its name and colour; the closest one.
    private func destination(holding path: String) -> DestinationConfig? {
        settings.destinations.filter { !$0.isCloud && (path == $0.path || path.hasPrefix($0.path + "/")) }.max { $0.path.count < $1.path.count }
    }

    /// What is copied is kept; starting the batch again goes on.
    func stopBatch(_ id: String) {
        guard let b = batches.first(where: { $0.id == id }), b.status.state.isActive else { return }
        if b.status.state == .checking {
            update(id) { s in s.state = s.started == nil ? .prepared : .stopped }
            return
        }
        stop(jobs: Set(b.status.jobs.map(\.journalID)))
        refreshBatches()
    }

    /// Takes a batch out of the app. Nothing copied is deleted. A running one is stopped first.
    func removeBatch(_ id: String) {
        stopBatch(id)
        update(id) { $0.state = .removed; $0.finished = $0.finished ?? Date() }
        batches.removeAll { $0.id == id }
    }

    /// Writes where the batches are, from their transfers. A Resume or a Try again pressed in the app
    /// makes a new transfer of the same journal id: it is followed too.
    func refreshBatches() {
        for b in batches where b.status.state != .checking {
            let mine = Dictionary(jobs.filter { j in b.status.jobs.contains { $0.journalID == j.spec.id } }.map { ($0.spec.id, $0) }, uniquingKeysWith: { a, _ in a })
            guard !mine.isEmpty || b.status.state == .running else { continue }
            update(b.id) { s in
                for i in s.jobs.indices {
                    if let j = mine[s.jobs[i].journalID] { Self.copyState(of: j, to: &s.jobs[i]) }
                    else if s.jobs[i].state == .running || s.jobs[i].state == .queued { s.jobs[i].state = .stopped }
                }
                s.settle()
            }
        }
        // Done: its transfers and HISTORY tell the rest; `replica batch status` still answers.
        // (A certificate written after the seal is waited for.)
        batches.removeAll { b in
            b.status.state == .done && !jobs.contains { j in j.reportBuilding != nil && b.status.jobs.contains { $0.journalID == j.spec.id } }
        }
    }

    private static func copyState(of j: TransferJob, to s: inout BatchStatus.Job) {
        switch j.state {
        case .queued: s.state = .queued
        case .running: s.state = .running
        case .sealed, .copied: s.state = .done
        case .failed: s.state = .failed
        case .interrupted: s.state = .stopped
        }
        s.sealed = j.state == .sealed
        s.phase = nil; s.percent = nil; s.bytesPerSecond = nil
        if j.state == .running {
            s.phase = j.phase.rawValue
            if let p = j.progress {
                s.files = p.totalFiles; s.bytes = p.totalBytes
                let done = p.phase == .copying ? p.sourceBytesRead : p.destinationBytes.min() ?? 0
                if p.totalBytes > 0 { s.percent = (min(1, Double(done) / Double(p.totalBytes)) * 1000).rounded() / 10 }
                s.bytesPerSecond = j.rate(lane: 0)?.rounded()
            }
        }
        s.messages = j.log.filter { $0.level != .info }.suffix(50).map(\.text)
        s.certificate = j.certificate?.path
        if let r = j.result {
            s.files = r.fileCount; s.bytes = r.byteCount
            s.sourceFailing = r.sourceHealth.verdict == .unreliable
            s.destinations = r.destinations.map { d in
                var o = BatchStatus.Destination(path: d.url.path)
                o.state = d.state.rawValue; o.filesVerified = d.filesVerified; o.mhl = d.mhlURL?.path
                o.failureCount = d.failures.count
                o.failures = d.failures.prefix(50).map { .init(path: $0.path, kind: $0.kind.rawValue, detail: $0.detail) }
                return o
            }
        } else { s.destinations = j.spec.destinations.map { BatchStatus.Destination(path: $0.path) } }
    }
}
