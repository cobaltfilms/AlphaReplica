import SwiftUI
import ReplicaEngine
import ReplicaCloud

struct TransfersPane: View {
    @EnvironmentObject var model: OffloadModel
    let mode: SourceMode
    @ObservedObject var cockpit: CockpitCopies
    @State private var tab = 0
    @State private var bottomTab = 0

    var body: some View {
        VStack(spacing: 0) {
            let mine = model.jobs(in: mode)
            let running = mine.filter { $0.state == .running }.count
            let finished = mine.filter { !$0.isActive }.count
            PaneHeader(tabs: ["Transfers"], selected: $tab, note: "\(running) running · \(finished) finished")
            ThroughputStrip(mode: mode)
            let batches = mode == .copy ? model.batches : []
            let fromCockpit = mode == .copy && (!cockpit.waiting.isEmpty || cockpit.problem != nil)
            if mode == .copy && cockpit.isConfigured && cockpit.linked && !fromCockpit { CockpitIdleLine() }
            if mine.isEmpty && batches.isEmpty && !fromCockpit {
                EmptyTransfers(mode: mode)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if fromCockpit { CockpitCopiesSection(copies: cockpit) }
                        ForEach(batches) { BatchCard(prepared: $0) }
                        ForEach(mine) { JobRow(job: $0) }
                    }
                }
                if finished > 0 {
                    HStack { Spacer(); Button("Clear finished") { model.clearFinished(mode) }.buttonStyle(ConsoleButtonStyle(small: true)) }
                        .padding(8)
                }
            }
            if let job = mine.first(where: { $0.id == model.selectedJobID }) ?? mine.first {
                PaneHeader(tabs: ["Log"], selected: $bottomTab, note: job.label)
                LogView(job: job).frame(height: 180)
            }
        }
        .background(Theme.b2)
    }
}

struct EmptyTransfers: View {
    @EnvironmentObject var model: OffloadModel
    let mode: SourceMode
    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "arrow.right.doc.on.clipboard").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.t3)
            Text(hint).font(Theme.ui(12.5)).foregroundStyle(Theme.t2).multilineTextAlignment(.center)
            Text("Every copy is read back and sealed with an ASC MHL before a card counts as safe.")
                .font(Theme.ui(11)).foregroundStyle(Theme.t3).multilineTextAlignment(.center)
            Spacer()
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    var hint: String {
        if model.settings.destinations(for: mode).isEmpty {
            return mode == .offload ? "\(model.settings.project.name) has no destination yet: add one on the right (a RAID, a NAS share, a shuttle drive, a cloud), or use one you already have."
                                    : "Add a destination on the right: a RAID, a NAS share or a shuttle drive."
        }
        if model.sources(in: mode).isEmpty { return mode == .offload ? "Insert a card or drop a folder of rushes on the left." : "Choose a drive or drop a folder on the left." }
        let n = model.pendingSources(mode).count
        if n == 0 { return "Link a source to a destination: click a destination name on its card, or drag it onto the destination." }
        return "Press Start to copy \(n == 1 ? "it" : "all \(n)")."
    }
}

struct JobRow: View {
    @EnvironmentObject var model: OffloadModel
    @ObservedObject var job: TransferJob

    var body: some View {
        let selected = model.selectedJobID == job.id
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Text(job.label).font(Theme.ui(13, .semibold))
                Text(summary).font(Theme.mono(11)).foregroundStyle(Theme.t3)
                Spacer()
                Text(phaseLabel).font(.system(size: 9.5, weight: .semibold)).tracking(0.8).foregroundStyle(phaseColor)
            }
            if job.state == .sealed || job.state == .copied || job.state == .failed, let r = job.result {
                SealRow(job: job, result: r)
            } else {
                ForEach(Array(job.destinationIDs.enumerated()), id: \.offset) { i, id in
                    Lane(job: job, index: i, destination: model.destination(id))
                }
                if job.state == .running, let p = job.progress, let f = p.currentFile {
                    Text("\(job.phase == .verifying ? "Reading back" : "Copying") \(f) · \(p.filesDone) of \(p.totalFiles) files")
                        .font(Theme.mono(10)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                }
                if job.state == .interrupted {
                    HStack {
                        Text(job.spec.destinations.isEmpty ? "Stopped. What was already sent is read back, not sent again."
                                                            : "Stopped. Already copied files are kept and will not be read again.")
                            .font(Theme.ui(11)).foregroundStyle(Theme.warn)
                        Spacer()
                        Button("Resume") { model.resume(job) }.buttonStyle(ConsoleButtonStyle(small: true))
                    }
                }
            }
            ForEach(job.cloud) { CloudLane(job: $0, parent: job) }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(selected ? Theme.accent.opacity(0.05) : Theme.b2)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .contentShape(Rectangle())
        .onTapGesture { model.selectedJobID = job.id }
    }

    var summary: String {
        guard let p = job.progress else { return job.state == .queued ? "waiting" : "" }
        return "\(ByteCount.format(p.totalBytes)) · \(p.totalFiles) files"
    }

    var phaseLabel: String {
        switch job.state {
        case .queued: return "QUEUED"
        case .interrupted: return "STOPPED"
        case .sealed: return "SEALED"
        case .copied: return "COPIED · NOT SEALED"
        case .failed: return "NOT SEALED"
        case .running where job.spec.destinations.isEmpty:
            return "SENDING TO THE CLOUD"
        case .running:
            var s = OffloadModel.phaseText(job.phase).uppercased()
            if let eta = eta { s += " · \(eta) LEFT" }
            else if job.phase == .verifying || job.phase == .copying { s += " · ESTIMATING" }
            return s
        }
    }

    var phaseColor: Color {
        switch job.state {
        case .sealed: return Theme.ok
        case .failed, .interrupted: return Theme.error
        case .running: return job.phase == .verifying ? Theme.ok : Theme.accent
        default: return Theme.t3
        }
    }

    var eta: String? {
        guard let left = job.secondsLeft, left.isFinite else { return nil }
        let s = Int(left.rounded(.up))
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

/// One destination inside a job: colour, name, bar, rate, bytes, state.
struct Lane: View {
    @ObservedObject var job: TransferJob
    let index: Int
    let destination: DestinationConfig?

    var body: some View {
        let color = destination?.kind.color ?? Theme.t3
        let p = job.progress
        let total = max(p?.totalBytes ?? 0, 1)
        let done = p?.destinationBytes[safe: index] ?? 0
        let verifying = job.phase == .verifying || job.phase == .healing
        let failed = job.result?.destinations[safe: index]?.state == .failed
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
                // A batch may copy to a folder that is not one of the destinations: its path says where.
                Text(destination?.name ?? job.spec.destinations[safe: index]?.deletingLastPathComponent().path ?? "—").lineLimit(1).truncationMode(.middle)
            }
            .frame(width: 150, alignment: .leading).foregroundStyle(Theme.t2)
            Bar(fraction: job.state == .queued ? 0 : Double(done) / Double(total),
                color: failed ? Theme.error : verifying ? Theme.ok : color, height: 6)
            Text(rate(done)).frame(width: 92, alignment: .trailing)
            Text(job.state == .queued ? "—" : "\(gb(done)) / \(ByteCount.format(total))").frame(width: 118, alignment: .trailing)
            Text(job.state == .queued ? "QUEUED" : verifying ? "VERIFY" : job.phase == .sealing ? "SEAL" : "COPY")
                .font(.system(size: 9.5, weight: .semibold)).tracking(0.7)
                .foregroundStyle(job.state == .queued ? Theme.t3 : verifying ? Theme.ok : color)
                .frame(width: 56, alignment: .trailing)
        }
        .font(Theme.mono(11))
    }

    func gb(_ n: UInt64) -> String { String(format: "%.1f", Double(n) / 1e9) }
    func rate(_ done: UInt64) -> String {
        guard job.state == .running, let r = job.rate(lane: index) else { return "—" }
        return ByteCount.format(UInt64(r)) + "/s"
    }
}

struct SealRow: View {
    @EnvironmentObject var model: OffloadModel
    @ObservedObject var job: TransferJob
    let result: CopyResult

    var body: some View {
        let sealed = job.state == .sealed
        let tint = sealed ? Theme.ok : job.state == .copied ? Theme.warn : Theme.error
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(sealed ? "VERIFIED" : job.state == .copied ? "COPIED" : "NOT SEALED")
                    .font(Theme.ui(11, .semibold)).tracking(0.4).foregroundStyle(tint)
                Text(detail).font(Theme.ui(11)).foregroundStyle(Theme.t2).lineLimit(2)
                Spacer()
                if model.canCreateHDE(job) {
                    Button("Create HDE") { model.createHDE(job) }.buttonStyle(ConsoleButtonStyle(small: true))
                        .help("Encode the ARRIRAW clips to HDE (lossless, about 40 % smaller) from this sealed copy, then copy the HDE to the other destinations. The ARRIRAW is kept.")
                } else if job.hde == "running" {
                    HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("HDE…").font(Theme.ui(11)).foregroundStyle(Theme.t2) }
                } else if job.hde == "done" {
                    Pill(text: "HDE done", style: .ok)
                } else if job.hde == "failed" {
                    Pill(text: "HDE failed", style: .error)
                }
                if model.canTryAgain(job) {
                    Button("Try again") { model.resume(job) }.buttonStyle(ConsoleButtonStyle(small: true))
                        .help("Copies the files that failed again (a file cut short goes on from where it stopped) and reads back only what was not verified yet. The files already verified are not read again.")
                }
                if let c = job.certificate {
                    Button("Certificate") { NSWorkspace.shared.open(c) }.buttonStyle(ConsoleButtonStyle(small: true))
                } else if let b = job.reportBuilding {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("Report \(b.done)/\(b.of) clips…").font(Theme.ui(11)).foregroundStyle(Theme.t2)
                    }
                    .help("The certificate and its picture report are being written: stills and metadata are read from the sealed copy, clip by clip.")
                }
                if let s = model.sources.first(where: { $0.id == job.sourceID }), s.isEjectable {
                    Button("Eject") { model.requestEject(s) }.buttonStyle(ConsoleButtonStyle(small: true))
                }
            }
            ForEach(Array(result.destinations.enumerated()), id: \.offset) { _, d in
                if !d.failures.isEmpty {
                    ForEach(Array(d.failures.prefix(3).enumerated()), id: \.offset) { _, f in
                        Text("✗ \(d.url.lastPathComponent): \(f.description)").font(Theme.mono(10.5)).foregroundStyle(Theme.error).lineLimit(1)
                            .help(f.description)
                    }
                    if d.failures.count > 3 {
                        Text("and \(d.failures.count - 3) more (see the log and the certificate)").font(Theme.mono(10.5)).foregroundStyle(Theme.error)
                    }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(0.07)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(0.22))))
    }

    var detail: String {
        let healed = result.destinations.reduce(0) { $0 + $1.healed.count }
        var s = "\(result.fileCount) files on \(result.destinations.count) destination\(result.destinations.count == 1 ? "" : "s") · \(job.spec.options.algorithms.map(\.name).joined(separator: " + "))"
        if healed > 0 { s += " · \(healed) copied again after a mismatch" }
        if let m = result.destinations.first?.mhlURL { s += " · ascmhl/\(m.lastPathComponent)" }
        return s
    }
}

struct LogView: View {
    @ObservedObject var job: TransferJob
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(job.log) { l in
                        HStack(alignment: .top, spacing: 10) {
                            Text(Self.time.string(from: l.date)).foregroundStyle(Theme.t3)
                            Text(l.text).foregroundStyle(l.level == .error ? Theme.error : l.level == .warning ? Theme.warn : Theme.t2)
                                .textSelection(.enabled)
                        }
                        .id(l.id)
                    }
                }
                .font(Theme.mono(10.5))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: job.log.count) { _ in if let last = job.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
        }
        .background(Theme.rgb(0x161616))
    }
    static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
}

/// One cloud destination of a card: waits for the drive seal, then sends, reads back and seals.
struct CloudLane: View {
    @EnvironmentObject var model: OffloadModel
    @ObservedObject var job: CloudJob
    let parent: TransferJob

    var body: some View {
        let p = job.progress
        let total = max(p?.totalBytes ?? 0, 1)
        let done = job.isDone ? total : (p?.bytes ?? 0)
        let tint = tagColor
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                HStack(spacing: 7) {
                    Image(systemName: "icloud.and.arrow.up").font(.system(size: 9)).foregroundStyle(Theme.cloud).frame(width: 8)
                    Text(job.name).lineLimit(1)
                }
                .frame(width: 150, alignment: .leading).foregroundStyle(Theme.t2)
                Bar(fraction: job.state == .waiting || job.state == .queued ? 0 : Double(done) / Double(total),
                    color: job.state == .failed ? Theme.error : job.isDone || job.phase == .verifying ? Theme.ok : Theme.cloud, height: 6)
                Text(rate).frame(width: 92, alignment: .trailing)
                Text(job.state == .running && p != nil ? "\(ByteCount.format(done)) / \(ByteCount.format(total))" : left)
                    .frame(width: 118, alignment: .trailing).lineLimit(1).minimumScaleFactor(0.75)
                Text(tag).font(.system(size: 9.5, weight: .semibold)).tracking(0.7).foregroundStyle(tint).frame(width: 56, alignment: .trailing)
            }
            .font(Theme.mono(11))
            .help(job.target.rcloneSpec)
            if let n = job.note, !job.isActive {
                HStack {
                    Text(n).font(Theme.ui(10.5)).foregroundStyle(job.state == .interrupted ? Theme.warn : Theme.error).lineLimit(2)
                    Spacer()
                    if job.spec != nil { Button("Resume") { model.resumeCloud(job) }.buttonStyle(ConsoleButtonStyle(small: true)) }
                }
            } else if let r = job.result {
                HStack(spacing: 8) {
                    Text(summary(r)).font(Theme.ui(10.5)).foregroundStyle(r.state == .failed ? Theme.error : Theme.t3).lineLimit(2)
                    Spacer()
                    if r.state == .failed { Button("Try again") { model.resumeCloud(job) }.buttonStyle(ConsoleButtonStyle(small: true)) }
                    if let c = job.certificate { Button("Certificate") { NSWorkspace.shared.open(c) }.buttonStyle(ConsoleButtonStyle(small: true)) }
                }
            } else if job.state == .running, let f = p?.current.first {
                Text("\(phaseText) \(f)" + ((p?.current.count ?? 0) > 1 ? " + \((p?.current.count ?? 1) - 1) more" : ""))
                    .font(Theme.mono(10)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    var phaseText: String {
        switch job.phase {
        case .hashing: "Hashing"
        case .uploading: "Sending"
        case .verifying: "Reading back"
        case .healing: "Sending again"
        default: ""
        }
    }

    var tag: String {
        switch job.state {
        case .waiting: return "WAIT"
        case .queued: return "QUEUED"
        case .sealed: return "SEALED"
        case .verified: return "VERIFIED"
        case .failed: return "FAILED"
        case .interrupted: return "STOPPED"
        case .running:
            switch job.phase {
            case .scanning, .listing: return "LIST"
            case .hashing: return "HASH"
            case .uploading: return "SEND"
            case .verifying: return "VERIFY"
            case .healing: return "RESEND"
            case .sealing, .done: return "SEAL"
            }
        }
    }

    var tagColor: Color {
        switch job.state {
        case .sealed, .verified: return Theme.ok
        case .failed: return Theme.error
        case .interrupted: return Theme.warn
        case .waiting, .queued: return Theme.t3
        case .running: return job.phase == .verifying ? Theme.ok : Theme.cloud
        }
    }

    var left: String {
        switch job.state {
        case .waiting: return parent.spec.destinations.isEmpty ? "—" : "after the drives"
        case .queued: return "queued"
        default: return "—"
        }
    }

    func summary(_ r: CloudResult) -> String {
        var s = "\(r.filesVerified)/\(r.fileCount) files · sent \(ByteCount.format(r.uploadedBytes))"
        s += r.state == .verified ? " · provider \(r.verificationHash)" : " · read back \(r.verificationHash)"
        if !r.healed.isEmpty { s += " · \(r.healed.count) sent again" }
        if let f = r.failures.first { s += " · ✗ \(f.description)" }
        return s
    }

    var rate: String {
        guard job.state == .running, let r = job.rate else { return "—" }
        return ByteCount.format(UInt64(r)) + "/s"
    }
}
