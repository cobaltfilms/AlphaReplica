import SwiftUI
import ReplicaBatch
import ReplicaEngine

/// A batch prepared from the command line, above COPY's transfers: what it would copy and where, and
/// Start. Its copies are listed below as any other once they are started.
struct BatchCard: View {
    @EnvironmentObject var model: OffloadModel
    let prepared: PreparedBatch
    /// More than this are summed up: the pane is for the transfers too.
    static let shown = 6

    var body: some View {
        let s = prepared.status
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "list.bullet.rectangle").font(.system(size: 12)).foregroundStyle(Theme.accent)
                Text(s.name.isEmpty ? "Batch" : s.name).font(Theme.ui(13, .semibold)).lineLimit(1)
                Text(summary).font(Theme.mono(11)).foregroundStyle(Theme.t3).lineLimit(1)
                Spacer()
                Text(label).font(.system(size: 9.5, weight: .semibold)).tracking(0.8).foregroundStyle(tint)
                if s.state.isActive {
                    Button("Stop") { model.stopBatch(s.id) }.buttonStyle(ConsoleButtonStyle(small: true))
                        .help("Stops the copies of this batch only. What is copied is kept.")
                } else {
                    Button("Remove") { model.removeBatch(s.id) }.buttonStyle(ConsoleButtonStyle(small: true))
                        .help("Takes the batch out of the list. Nothing already copied is deleted.")
                    Button(s.started == nil ? "Start" : "Go on") { model.startBatch(s.id) }.buttonStyle(ConsoleButtonStyle(primary: true, small: true))
                        .help(s.started == nil ? "Starts the copies of this batch" : "Goes on with the copies that are not done")
                }
            }
            if !s.note.isEmpty { Text(s.note).font(Theme.ui(11)).foregroundStyle(Theme.t2).lineLimit(3) }
            // Once started, the transfers below say it better.
            if !s.state.isActive {
                ForEach(prepared.batch.jobs.prefix(Self.shown), id: \.id) { j in row(j) }
                if prepared.batch.jobs.count > Self.shown {
                    Text("and \(prepared.batch.jobs.count - Self.shown) more").font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
                        .help(prepared.batch.jobs.dropFirst(Self.shown).map { "\($0.from) → \($0.destinations.map(\.path).joined(separator: ", "))" }.joined(separator: "\n"))
                }
            }
            ForEach(Array(s.problems.prefix(5).enumerated()), id: \.offset) { _, p in
                Text("✗ \(p.description)").font(Theme.ui(11)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.accent.opacity(0.06))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private func row(_ j: BatchJob) -> some View {
        let p = prepared.plan.jobs.first { $0.id == j.id }
        let done = prepared.status.jobs.first { $0.id == j.id }?.state == .done
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.system(size: 9)).foregroundStyle(done ? Theme.ok : Theme.t3)
                Text(j.shownLabel).font(Theme.ui(11.5, .medium)).lineLimit(1)
                Text("\(j.from) → \(j.destinations.map(\.path).joined(separator: " · "))")
                    .font(Theme.mono(10)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                    .help("\(j.from)\n→ " + j.destinations.map(\.path).joined(separator: "\n→ "))
                Spacer(minLength: 8)
                if let n = j.include?.count { Text("\(n) selected").font(Theme.mono(10)).foregroundStyle(Theme.t2).help(j.include!.joined(separator: "\n")) }
                if let p { Text("\(ByteCount.format(p.bytes)) · \(p.files) files").font(Theme.mono(10.5)).foregroundStyle(Theme.t2) }
            }
            ForEach(Array((p?.warnings ?? []).enumerated()), id: \.offset) { _, w in
                Text("! \(w)").font(Theme.ui(10.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true).padding(.leading, 17)
            }
        }
    }

    private var summary: String {
        let n = prepared.batch.jobs.count, done = n - prepared.status.remaining.count
        return "\(done > 0 ? "\(done) of " : "")\(n) cop\(n == 1 ? "y" : "ies")\(done > 0 ? " done" : "") · \(ByteCount.format(prepared.plan.bytes)) · \(prepared.plan.files) files"
    }

    private var label: String {
        switch prepared.status.state {
        case .prepared: "READY"
        case .checking: "CHECKING"
        case .running: "RUNNING"
        case .done: "DONE"
        case .failed: "NOT SEALED"
        case .stopped, .interrupted: "STOPPED"
        case .removed: "REMOVED"
        }
    }
    private var tint: Color {
        switch prepared.status.state {
        case .failed: Theme.error
        case .stopped, .interrupted: Theme.warn
        case .done: Theme.ok
        default: Theme.accent
        }
    }
}
