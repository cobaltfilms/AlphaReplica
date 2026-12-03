import Foundation
import SwiftUI
import ReplicaEngine
import ReplicaReports
import ReplicaCloud

/// One card (or folder) → one cloud folder. It waits for the card's sealed copy on a drive, then is
/// sent from there by its own queue, beside the next cards' offloads: the card can be ejected as
/// soon as the drives are sealed. Without any drive destination it is sent from the source itself.
final class CloudJob: ObservableObject, Identifiable {
    enum State: String { case waiting, queued, running, sealed, verified, failed, interrupted }

    let id = UUID()
    let destinationID: UUID
    let name: String
    /// The cloud folder this card goes to (the destination's folder + the card's folder template).
    let target: CloudTarget
    let options: CloudOptions
    /// Known once the source is (the sealed copy, or the source itself).
    var spec: CloudStageSpec?
    @Published var state: State = .waiting
    @Published var phase: CloudPhase = .scanning
    @Published var progress: CloudProgress?
    @Published var result: CloudResult?
    @Published var certificate: URL?
    /// Why it never started, or stopped.
    @Published var note: String?
    var startedAt: Date?
    private var phaseOf: CloudPhase?
    private var phaseStartedAt: Date?

    init(destinationID: UUID, name: String, target: CloudTarget, options: CloudOptions) {
        self.destinationID = destinationID; self.name = name; self.target = target; self.options = options
    }

    var isActive: Bool { state == .waiting || state == .queued || state == .running }
    var isDone: Bool { state == .sealed || state == .verified }

    func update(_ p: CloudProgress) {
        if p.phase != phaseOf { phaseOf = p.phase; phaseStartedAt = Date() }
        progress = p
    }

    /// Bytes per second in the current phase: rclone's own average, else measured here.
    var rate: Double? {
        guard let p = progress else { return nil }
        if p.speed > 0 { return p.speed }
        guard let start = phaseStartedAt, Date().timeIntervalSince(start) > 1, p.bytes > 0 else { return nil }
        return Double(p.bytes) / Date().timeIntervalSince(start)
    }

    var secondsLeft: Double? {
        guard let p = progress, p.totalBytes > p.bytes, let r = rate, r > 0 else { return nil }
        return Double(p.totalBytes - p.bytes) / r
    }
}

/// rclone with AlphaReplica's accounts, built once (off the main thread: it checks the accounts file).
final class RcloneProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: Rclone?
    /// Tests and the self-test: an rclone with a throwaway config, so the keychain is never touched.
    var override: Rclone?

    func get() throws -> Rclone {
        lock.lock(); defer { lock.unlock() }
        if let o = override { return o }
        if let c = cached { return c }
        let r = try Rclone.standard()
        cached = r
        return r
    }

    /// The rclone program, without opening any account (for "rclone 1.76.0 · path" in Settings).
    var executable: URL? { override?.executable ?? Rclone.locate() }
}

extension OffloadModel {
    // MARK: Cloud destinations

    @discardableResult
    func addCloudDestination(remote: String, path: String, name: String, verification: CloudVerification = .readBack,
                             transfers: Int = 4, bandwidthLimit: String = "", toProject: Bool = true) -> DestinationConfig? {
        let cloud = CloudDestination(remote: remote, path: path, verification: verification, transfers: transfers, bandwidthLimit: bandwidthLimit)
        if let p = cloud.target.problem { lastError = "This cloud folder cannot be used: \(p)."; return nil }
        let spec = cloud.target.rcloneSpec
        if let known = settings.destinations.first(where: { $0.cloud?.target == cloud.target }) {
            if toProject && !settings.currentProject.destinationIDs.contains(known.id) { addToProject(known); return known }
            lastError = "\(spec) is already a destination."
            return nil
        }
        let d = DestinationConfig(path: spec, name: name.isEmpty ? (remote.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : remote) : name,
                                  kind: .cloud, receivesEveryCard: true, cloud: cloud)
        settings.destinations.append(d)
        if toProject { settings.currentProject.destinationIDs.append(d.id) }
        for i in sources.indices where (toProject && sources[i].mode == .offload) || sources[i].targets.isEmpty { sources[i].targets.insert(d.id) }
        return d
    }

    func updateCloudDestination(_ id: UUID, _ change: (inout CloudDestination) -> Void) {
        guard let i = settings.destinations.firstIndex(where: { $0.id == id }), var c = settings.destinations[i].cloud else { return }
        change(&c)
        c.transfers = min(max(c.transfers, 1), 32)
        settings.destinations[i].cloud = c
        settings.destinations[i].path = c.target.rcloneSpec
    }

    /// The accounts in AlphaReplica's rclone config, and rclone's state, read in the background.
    func refreshCloudAccounts() {
        let provider = rclone
        Task.detached(priority: .utility) {
            let result = Result { () throws -> (String, [CloudRemote]) in
                let r = try provider.get()
                return (r.version() ?? "?", try CloudAccounts(rclone: r).remotes())
            }
            await MainActor.run {
                switch result {
                case .success(let (v, list)):
                    self.cloudAccounts = list
                    self.cloudStatus = "rclone \(v)"
                case .failure(let e):
                    self.cloudAccounts = []
                    self.cloudStatus = "\(e)"
                }
            }
        }
    }

    // MARK: Jobs

    /// The cloud jobs for `s`'s cloud destinations, waiting for the drives.
    func makeCloudJobs(for s: SourceItem, destinations: [DestinationConfig], options: CopyOptions, relativePath rel: String) -> [CloudJob] {
        destinations.compactMap { d -> CloudJob? in
            guard let c = d.cloud else { return nil }
            var o = CloudOptions(copy: options)
            o.verification = c.verification
            o.transfers = c.transfers
            o.bandwidthLimit = c.bandwidthLimit
            return CloudJob(destinationID: d.id, name: d.name, target: c.target.appending(rel), options: o)
        }
    }

    /// The drives are done: send the first sealed copy to each cloud destination (never an unproven copy).
    func releaseCloudJobs(of job: TransferJob, result r: CopyResult) {
        guard !job.cloud.isEmpty else { return }
        guard let sealed = r.destinations.first(where: { $0.state == .sealed })?.url else {
            for c in job.cloud where c.state == .waiting {
                c.state = .failed
                c.note = "Not sent: no drive copy was sealed, and a cloud copy is only ever made from a sealed one."
                job.append("☁ \(c.name): not sent — no sealed copy to send from", .error)
            }
            return
        }
        for c in job.cloud where c.state == .waiting {
            c.spec = CloudStageSpec(source: sealed, target: c.target, options: c.options)
            c.state = .queued
            job.append("☁ \(c.name): queued, from \(sealed.path) → \(c.target.rcloneSpec)")
        }
        runCloud()
    }

    /// Start queued uploads, oldest first, up to `cloudUploadsAtOnce` at a time.
    func runCloud() {
        let all = jobs.reversed().flatMap { j in j.cloud.map { (j, $0) } }
        var running = all.filter { $0.1.state == .running }.count
        let limit = min(max(settings.cloudUploadsAtOnce, 1), 8)
        for (parent, c) in all where c.state == .queued && running < limit {
            startCloud(c, parent: parent)
            running += 1
        }
    }

    private func startCloud(_ c: CloudJob, parent: TransferJob) {
        guard let spec = c.spec else { return }
        c.state = .running
        c.startedAt = Date()
        c.note = nil
        parent.append("☁ \(c.name): \(c.options.verification == .readBack ? "sending, then reading every file back" : "sending, then comparing the provider's checksums")"
                      + " · \(c.options.transfers) at a time" + (c.options.bandwidthLimit.isEmpty ? "" : " · limit \(c.options.bandwidthLimit)"))
        let provider = rclone
        let journal = self.journal
        Task.detached(priority: .utility) {
            let copier: CloudCopier
            do {
                copier = CloudCopier(rclone: try provider.get(), journal: journal)
            } catch {
                await MainActor.run { self.cloudStopped(c, parent: parent, error: error) }
                return
            }
            await MainActor.run { self.cloudCopiers[c.id] = copier }
            let pending = Locked<CloudProgress?>(nil)
            do {
                let r = try copier.run(spec) { e in
                    switch e {
                    case .progress(let p):
                        pending.set(p)
                        DispatchQueue.main.async { if let p = pending.exchange(nil) { c.update(p) } }
                    case .phase(let ph): DispatchQueue.main.async { c.phase = ph }
                    case .info(let i): DispatchQueue.main.async { parent.append("☁ \(c.name): \(i)") }
                    case .warning(let w): DispatchQueue.main.async { parent.append("☁ \(c.name): \(w)", .warning) }
                    case .fileFailed(let f): DispatchQueue.main.async { parent.append("☁ \(c.name): \(f)", .error) }
                    }
                }
                await MainActor.run { self.cloudFinished(c, parent: parent, result: r) }
            } catch {
                await MainActor.run { self.cloudStopped(c, parent: parent, error: error) }
            }
        }
    }

    private func cloudStopped(_ c: CloudJob, parent: TransferJob, error: Error) {
        cloudCopiers[c.id] = nil
        c.state = .interrupted
        c.note = "\(error)"
        parent.append("☁ \(c.name): \(error)", .error)
        Notifier.post(title: "\(parent.label) → \(c.name) stopped", body: "\(error)", failure: true, settings: settings.notifications)
        cloudOnlyParentUpdate(parent)
        runCloud()
    }

    private func cloudFinished(_ c: CloudJob, parent: TransferJob, result r: CloudResult) {
        cloudCopiers[c.id] = nil
        c.result = r
        c.state = r.state == .sealed ? .sealed : r.state == .verified ? .verified : .failed
        let secs = r.finished.timeIntervalSince(r.started)
        let verdict = r.state == .sealed ? "sealed in the cloud" : r.state == .verified ? "verified by the provider (\(r.verificationHash))" : "not sealed"
        parent.append("☁ \(c.name): \(verdict) · \(r.filesVerified)/\(r.fileCount) files"
                      + (r.unchanged > 0 ? " (\(r.unchanged) already sealed)" : "")
                      + " · sent \(ByteCount.format(r.uploadedBytes)) in \(String(format: "%.0f", secs)) s"
                      + (r.healed.isEmpty ? "" : " · \(r.healed.count) sent again after a mismatch"), r.state == .failed ? .error : .info)

        if parent.preset.writeCertificate {
            let number = String(format: "%04d", settings.nextReportNumber)
            settings.nextReportNumber += 1
            let project = certificateProject(for: parent)
            let cert = Certificate(cloud: r, options: c.options, project: project, card: parent.label, info: parent.info, reportNumber: number)
            let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
            do {
                let w = try cert.write(to: reportsFolder.appendingPathComponent(df.string(from: Date())))
                c.certificate = w.pdf
                parent.append("☁ \(c.name): certificate \(w.pdf?.lastPathComponent ?? "")")
            } catch {
                parent.append("☁ \(c.name): could not write the certificate: \(error)", .error)
            }
        }
        // The card's history entry gains the cloud folder (or gets one, for a card sent only to clouds).
        if let i = history.firstIndex(where: { $0.id == parent.id }) {
            history[i].destinations.append(r.target.rcloneSpec)
            history[i].states.append(r.state.rawValue)
            if parent.spec.destinations.isEmpty { history[i].sealed = history[i].sealed && r.state == .sealed }
        } else {
            history.insert(HistoryEntry(id: parent.id, date: Date(), project: parent.project?.name ?? "",
                                        shootDay: parent.project?.shootDay ?? "", card: parent.label,
                                        files: r.fileCount, bytes: r.byteCount, sealed: r.state == .sealed,
                                        destinations: [r.target.rcloneSpec], states: [r.state.rawValue],
                                        certificate: c.certificate?.path, mode: parent.mode), at: 0)
        }
        saveHistory()
        let ok = r.state != .failed
        Notifier.post(title: ok ? "\(parent.label) \(r.state == .sealed ? "sealed" : "verified") in \(c.name)" : "\(parent.label) → \(c.name) needs attention",
                      body: ok ? "\(r.fileCount) files, \(ByteCount.format(r.byteCount))." : "Open AlphaReplica to see what failed.",
                      failure: !ok, settings: settings.notifications)
        cloudOnlyParentUpdate(parent)
        runCloud()
    }

    /// A card sent only to clouds has no drive verdict: its state follows its uploads.
    private func cloudOnlyParentUpdate(_ job: TransferJob) {
        guard job.spec.destinations.isEmpty, !job.cloud.contains(where: \.isActive) else { return }
        job.state = job.cloud.allSatisfy { $0.state == .sealed } ? .sealed
            : job.cloud.allSatisfy(\.isDone) ? .copied
            : job.cloud.contains { $0.state == .interrupted } ? .interrupted : .failed
        let rule = job.ruleID.flatMap { id in settings.rules.first { $0.id == id } }
        let wantsEject = rule?.ejectWhenSealed ?? (job.mode == .offload && job.preset.ejectWhenSealed)
        if job.cloud.allSatisfy(\.isDone), wantsEject, let s = sources.first(where: { $0.id == job.sourceID }), s.isEjectable,
           !jobs.contains(where: { $0.sourceID == s.id && ($0.isActive || $0.cloud.contains(where: \.isActive)) }) {
            eject(s, force: true)
        }
    }

    /// Send again an upload that stopped (or failed): what it already sent is read back, not sent again.
    func resumeCloud(_ c: CloudJob) {
        guard c.spec != nil, !c.isActive else { return }
        c.state = .queued
        c.result = nil
        c.note = nil
        if let parent = jobs.first(where: { $0.cloud.contains { $0 === c } }) {
            parent.append("☁ \(c.name): resuming")
            if parent.spec.destinations.isEmpty { parent.state = .running }
        }
        runCloud()
    }

    func stopCloud() {
        for copier in cloudCopiers.values { copier.cancel() }
        for j in jobs { for c in j.cloud where c.state == .queued || c.state == .waiting {
            c.state = .interrupted
            c.note = c.spec == nil ? "Not started" : "Stopped before it started"
        } }
    }

    var cloudJobsActive: Bool { jobs.contains { $0.cloud.contains { $0.state == .running || $0.state == .queued } } }
}
