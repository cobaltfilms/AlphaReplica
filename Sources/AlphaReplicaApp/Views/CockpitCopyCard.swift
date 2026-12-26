import SwiftUI
import ReplicaCockpit
import ReplicaEngine

/// COPY › From Cockpit: nothing at all until an address is set (Settings › General).
struct CockpitCopiesSection: View {
    @ObservedObject var copies: CockpitCopies

    var body: some View {
        if let p = copies.problem {
            HStack(spacing: 8) {
                Text(p).font(Theme.ui(11)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Try again") { copies.refresh() }.buttonStyle(ConsoleButtonStyle(small: true))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
        ForEach(copies.waiting) { CockpitCopyCard(copies: copies, copy: $0) }
    }
}

/// Cockpit answers and hands nothing over. A disk taken by a copy of this Mac shows as that copy.
struct CockpitIdleLine: View {
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Theme.ok).frame(width: 6, height: 6)
            Text("Linked to Cockpit, no disk waiting.").font(Theme.ui(11)).foregroundStyle(Theme.t2)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

/// A copy Cockpit hands over: one line per disk, each given one of the volumes plugged in here. Only the
/// disks with a volume are written; the others stay for later, or for another Mac.
struct CockpitCopyCard: View {
    @ObservedObject var copies: CockpitCopies
    let copy: CockpitCopy

    var body: some View {
        let picked = copies.picked(copy), busy = copies.busy.contains(copy.id), warned = copies.warnings[copy.id] ?? []
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.plus").font(.system(size: 12)).foregroundStyle(Theme.accent)
                Text(copy.name).font(Theme.ui(13, .semibold)).lineLimit(1)
                Text(summary).font(Theme.mono(11)).foregroundStyle(Theme.t3).lineLimit(1)
                Spacer()
                Text(busy ? "CHECKING" : "FROM COCKPIT").font(.system(size: 9.5, weight: .semibold)).tracking(0.8).foregroundStyle(Theme.accent)
                if copies.unmounted.contains(copy.id), let u = share {
                    Button("Connect to \(copy.source.share)") { NSWorkspace.shared.open(u) }.buttonStyle(ConsoleButtonStyle(small: true))
                }
                Button(warned.isEmpty ? (picked.count > 1 ? "Start \(picked.count) disks" : "Start") : "Start anyway") { copies.begin(copy, anyway: !warned.isEmpty) }
                    .buttonStyle(ConsoleButtonStyle(primary: true, small: true)).disabled(picked.isEmpty || busy)
                    .help("Copies to the disks that have a volume. The others wait, here or on another Mac.")
            }
            ForEach(copy.disks) { d in row(d, busy: busy) }
            ForEach(Array((copies.refusals[copy.id] ?? []).prefix(6).enumerated()), id: \.offset) { _, p in
                Text("✗ \(p)").font(Theme.ui(11)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(warned.prefix(6).enumerated()), id: \.offset) { _, w in
                Text("! \(w)").font(Theme.ui(11)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.accent.opacity(0.06))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private func row(_ d: CockpitCopy.Disk, busy: Bool) -> some View {
        HStack(spacing: 8) {
            Text(d.shownName).font(Theme.ui(11.5, .medium)).lineLimit(1)
            if let n = d.labels, !n.isEmpty { Text("no. " + n.joined(separator: ", ")).font(Theme.mono(10)).foregroundStyle(Theme.t3) }
            Spacer(minLength: 8)
            Text(ByteCount.format(d.bytes)).font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
            Picker("", selection: Binding(get: { copies.picks[d.id] ?? "" }, set: { copies.pick($0.isEmpty ? nil : $0, for: d.id, of: copy.id) })) {
                Text("Choose a volume").tag("")
                ForEach(copies.choices) { v in Text("\(v.name) — \(ByteCount.format(v.available)) free").tag(v.url.path) }
            }
            .labelsHidden().pickerStyle(.menu).controlSize(.small).frame(width: 220).disabled(busy)
        }
    }

    private var summary: String {
        let shared = copy.items.filter { $0.disks.count > 1 }.count
        let n = copy.disks.count
        return "\(n) disk\(n == 1 ? "" : "s") · \(ByteCount.format(copy.items.reduce(0) { $0 + $1.bytes })) to read"
            + (shared > 0 ? " · \(shared) in common" : "") + (copy.author.map { " · \($0)" } ?? "")
    }
    private var share: URL? {
        var c = URLComponents(); c.scheme = "smb"; c.host = copy.source.server; c.path = "/" + copy.source.share
        return c.url
    }
}
