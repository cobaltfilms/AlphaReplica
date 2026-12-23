import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ReplicaEngine
import ReplicaSync

/// SYNC: the saved syncs, the plan of the one selected (or its archive, or its runs), its settings.
struct SyncWorkspace: View {
    @EnvironmentObject var sync: SyncModel
    @State var middle = 0
    @State var right = 0
    @State private var restoring: String?
    @State private var left = 0

    var body: some View {
        HStack(spacing: 1) {
            SyncList().frame(width: 262).background(Theme.b2)
            VStack(spacing: 0) {
                PaneHeader(tabs: ["Plan", "Archive", "Runs"], selected: $middle, note: middle == 0 ? "nothing is written until you press Sync" : "")
                if let t = sync.task {
                    switch middle {
                    case 1: SyncArchiveView(task: t, selected: $restoring)
                    case 2: SyncRunsView(runs: sync.state(t.id).runs)
                    default: SyncPlanView(task: t)
                    }
                } else { empty }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.b2)
            VStack(spacing: 0) {
                if middle == 1 {
                    PaneHeader(tabs: ["Put back"], selected: $left)
                    if let t = sync.task { SyncRestorePane(task: t, selected: restoring) }
                } else {
                    PaneHeader(tabs: ["Rules", "Filter", "When", "Safety"], selected: $right)
                    if let t = sync.task { SyncSettings(task: t, tab: right).id(t.id).disabled(sync.state(t.id).work != nil) }
                }
                Spacer(minLength: 0)
            }
            .frame(width: 338).background(Theme.b2)
        }
        .background(Theme.line)
    }

    var empty: some View {
        VStack(spacing: 8) {
            Text("Two folders kept the same").font(Theme.ui(15, .semibold))
            Text("What one side has and the other has not is copied, and read back. A file that is there under another name or in another folder is recognised by its contents.")
                .font(Theme.ui(12)).foregroundStyle(Theme.t2).multilineTextAlignment(.center).frame(maxWidth: 420)
            Button("New sync…") { SyncPanels.new(sync) }.buttonStyle(ConsoleButtonStyle(primary: true)).padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
enum SyncPanels {
    static func folder(_ message: String, at path: String = "") -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.message = message
        if !path.isEmpty { p.directoryURL = URL(fileURLWithPath: path) }
        return p.runModal() == .OK ? p.url : nil
    }
    static func new(_ sync: SyncModel) {
        guard let a = folder("Folder or volume A"), let b = folder("Folder or volume B") else { return }
        sync.add(a: a.path, b: b.path)
    }
}

// MARK: - Left: the saved syncs

private struct SyncList: View {
    @EnvironmentObject var sync: SyncModel
    @State private var tab = 0
    @State private var over = false
    @State private var removing: SyncTask?

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(tabs: ["Syncs"], selected: $tab, note: "\(sync.tasks.count)")
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(sync.tasks) { t in card(t) }
                    Button { SyncPanels.new(sync) } label: {
                        VStack(spacing: 2) { Text("New sync…"); Text("or drop two folders") }
                            .font(Theme.ui(12)).foregroundStyle(over ? Theme.accent : Theme.t2)
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                            .background(RoundedRectangle(cornerRadius: 8).strokeBorder(over ? Theme.accent : Theme.rgb(0x4A4A4A), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $over) { drop($0) }
        .confirmationDialog("Forget \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { t in
            Button("Forget This Sync", role: .destructive) { sync.remove(t.id) }
        } message: { _ in Text("Its settings, its runs and what it knows of the last sync go. The two folders and their archives are not touched.") }
    }

    private func drop(_ items: [NSItemProvider]) -> Bool {
        Task { @MainActor in
            var paths: [String] = []
            for i in items {
                let u: URL? = await withCheckedContinuation { c in _ = i.loadObject(ofClass: URL.self) { u, _ in c.resume(returning: u) } }
                if let u, u.hasDirectoryPath { paths.append(u.path) }
            }
            guard !paths.isEmpty else { return }
            sync.add(a: paths[0], b: paths.count > 1 ? paths[1] : "")
        }
        return true
    }

    private func card(_ t: SyncTask) -> some View {
        let n = sync.state(t.id), on = sync.selected == t.id
        let (text, color): (String, Color) = {
            if let w = n.work { return (w.rawValue, Theme.accent) }
            if t.a.isEmpty || t.b.isEmpty { return ("Choose folders", Theme.warn) }
            if !n.there.a || !n.there.b { return ("Waiting for \(!n.there.a && !n.there.b ? "both" : n.there.a ? "B" : "A")", Theme.t2) }
            if n.proposal != nil { return ("Plan to look at", Theme.accent) }
            if let q = n.sheet?.toDecide, q > 0 { return ("\(q) to decide", Theme.warn) }
            guard let r = n.runs.first else { return ("Never run", Theme.t2) }
            return r.stopped ? ("Stopped", Theme.warn) : r.failed > 0 || !r.details.isEmpty ? ("Failed", Theme.error) : ("Done", Theme.ok)
        }()
        return Button { sync.selected = t.id } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(t.name).font(Theme.ui(12.5, .semibold)).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(text).font(Theme.ui(10.5, .semibold)).foregroundStyle(color).lineLimit(1).fixedSize()
                }
                path("A", t.a); path("B", t.b)
                Text(sync.whenText(t)).font(Theme.ui(10.5)).foregroundStyle(Theme.t2.opacity(0.85)).lineLimit(2)
            }
            .padding(11).frame(maxWidth: .infinity, alignment: .leading)
            .raised()
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? Theme.accent : .clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Compare") { sync.selected = t.id; sync.compare(t.id) }.disabled(n.work != nil)
            Button("Check Both Sides Whole") { sync.selected = t.id; sync.check(t.id) }.disabled(n.work != nil)
            Divider()
            Button("Forget…") { removing = t }.disabled(n.work != nil)
        }
    }
    private func path(_ side: String, _ p: String) -> some View {
        HStack(spacing: 6) {
            Text(side).foregroundStyle(side == "A" ? Theme.raid : Theme.nas)
            Text(p.isEmpty ? "–" : (p as NSString).abbreviatingWithTildeInPath).foregroundStyle(Theme.t2).lineLimit(1).truncationMode(.middle)
        }
        .font(Theme.mono(10.5)).help(p)
    }
}

// MARK: - Middle: the plan

private struct SyncPlanView: View {
    @EnvironmentObject var sync: SyncModel
    let task: SyncTask
    @State private var open: Set<Int> = []

    var body: some View {
        let n = sync.state(task.id)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                side(.a, n.there.a, n.sheet?.document.bytesBToA)
                Text(arrow).font(.system(size: 20)).foregroundStyle(Theme.accent).frame(width: 60)
                side(.b, n.there.b, n.sheet?.document.bytesAToB)
            }
            .padding(14)
            if let w = n.work { working(w, n.progress).padding(.horizontal, 14).padding(.bottom, 10) }
            if let m = n.message { said(m, n).padding(.horizontal, 14).padding(.bottom, 10) }
            if let p = task.problems.first, !task.a.isEmpty, !task.b.isEmpty {
                Text(p).foregroundStyle(Theme.warn).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 10)
            }
            if let p = n.proposal { waiting(p, shown: n.sheet?.proposal != nil).disabled(n.work != nil).padding(.horizontal, 14).padding(.bottom, 10) }
            if let s = n.sheet {
                let groups = s.groups(sync.show, sync.search), shown = groups.flatMap(\.lines), off = n.stale || n.work != nil
                bar(s, n.stale)
                if !s.picked.isEmpty { together(s, shown).disabled(off) }
                header(s, shown).disabled(off)
                list(s, groups).disabled(n.stale || n.work != nil).opacity(n.stale ? 0.5 : 1)
            } else if n.work == nil {
                VStack(spacing: 8) {
                    Text(!n.there.a || !n.there.b ? "Waiting for \(n.there.a ? "B" : n.there.b ? "A" : "both folders")" : "Compare to see what would be done")
                        .font(Theme.ui(13, .semibold))
                    Text("Comparing only reads.").foregroundStyle(Theme.t2)
                    Button("Compare") { sync.compare(task.id) }.buttonStyle(ConsoleButtonStyle())
                        .disabled(!n.there.a || !n.there.b || !task.problems.isEmpty).padding(.top, 4)
                }
                .frame(maxHeight: .infinity)
            } else { Spacer() }
        }
    }

    /// The plan a script left.
    private func waiting(_ p: SyncProposal, shown: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Plan left by a script, \(SyncModel.day.string(from: p.made)): \(p.lines) \(p.lines == 1 ? "line" : "lines")").font(Theme.ui(12, .semibold))
                if !p.note.isEmpty { Text(p.note).textSelection(.enabled) }
                Text(shown ? "Only these lines are done, when you press Sync. The rest of the two folders was not compared." : "It waits while the comparison is shown.").foregroundStyle(Theme.t2)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if !shown { Button("Show it") { sync.showProposal(task.id) }.buttonStyle(ConsoleButtonStyle(small: true)) }
            Button("Discard") { sync.discardProposal(task.id) }.buttonStyle(ConsoleButtonStyle(small: true)).help("Takes this plan away. No file is touched.")
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).raised()
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent.opacity(0.6)))
    }

    private var arrow: String {
        switch task.direction { case .twoWay: "⇄"; case .aToB: "→"; case .bToA: "←"; case .mirrorA: "⇒"; case .mirrorB: "⇐" }
    }

    private func side(_ s: SyncSide, _ there: Bool, _ gets: UInt64?) -> some View {
        let path = s == .a ? task.a : task.b
        return Button {
            guard let u = SyncPanels.folder("Folder or volume \(s.rawValue.uppercased())", at: path) else { return }
            sync.change { if s == .a { $0.a = u.path } else { $0.b = u.path } }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(s.rawValue.uppercased()).foregroundStyle(s == .a ? Theme.raid : Theme.nas)
                    Text(path.isEmpty ? "Choose a folder…" : (path as NSString).lastPathComponent).lineLimit(1)
                }
                .font(Theme.ui(13.5, .semibold))
                HStack(spacing: 0) {
                    Text(path.isEmpty ? " " : there ? (path as NSString).abbreviatingWithTildeInPath : "Not mounted: \(path)").truncationMode(.middle)
                    Spacer(minLength: 8)
                    if there, let free = VolumeSpace.query(URL(fileURLWithPath: path))?.free {
                        let short = (gets ?? 0) > free
                        Text((gets.map { $0 > 0 ? "\(ByteCount.format($0)) to write · " : "" } ?? "") + "\(ByteCount.format(free)) free").foregroundStyle(short ? Theme.error : Theme.t2).fixedSize()
                    }
                }
                .font(Theme.mono(10.5)).foregroundStyle(there || path.isEmpty ? Theme.t2 : Theme.warn).lineLimit(1)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).raised().contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(sync.state(task.id).work != nil).help("\(path)\nClick to choose another folder")
        .onDrop(of: [.fileURL], isTargeted: nil) { items in
            _ = items.first?.loadObject(ofClass: URL.self) { u, _ in
                guard let u, u.hasDirectoryPath else { return }
                Task { @MainActor in sync.change { if s == .a { $0.a = u.path } else { $0.b = u.path } } }
            }
            return true
        }
    }

    @ViewBuilder private func working(_ w: SyncModel.Work, _ p: SyncModel.Progress) -> some View {
        // A copy and a check compare first.
        if let l = p.looking, p.files == 0, p.bytes == 0 { looking(l, p.since) } else { moving(w, p) }
    }

    private func looking(_ l: SyncRun.Looking, _ since: Date) -> some View {
        let listing = !l.a.done || !l.b.done
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(listing ? "Comparing: listing the files of both sides" : l.toRead > 0 ? "Comparing: reading the files that may be the same" : "Comparing").font(Theme.ui(12, .semibold))
                Spacer()
                Text(since, style: .timer).font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
            }
            if listing {
                ProgressView().progressViewStyle(.linear).controlSize(.small).tint(Theme.accent)
                listed("A", Theme.raid, l.a); listed("B", Theme.nas, l.b)
            } else {
                if l.toRead > 0 { Bar(fraction: Double(l.read) / Double(l.toRead), color: Theme.accent) }
                Text("\(l.read) of \(l.toRead) read · A \(l.a.files) files · B \(l.b.files) files").font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
            }
        }
        .padding(12).raised()
    }
    private func listed(_ side: String, _ color: Color, _ s: SyncRun.Looking.Side) -> some View {
        HStack(spacing: 8) {
            Text(side).foregroundStyle(color)
            Text("\(s.files) files\(s.done ? ", all listed" : "")").fixedSize()
            if !s.done { Text(s.folder).foregroundStyle(Theme.t2).lineLimit(1).truncationMode(.middle).help(s.folder) }
        }
        .font(Theme.mono(10.5))
    }

    private func moving(_ w: SyncModel.Work, _ p: SyncModel.Progress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(w == .comparing ? "Comparing: reading names, then the files that may be the same" : w == .checking ? "Reading both sides whole" : "Copying and reading back").font(Theme.ui(12, .semibold))
                Spacer()
                if p.files > 0 || p.bytes > 0 {
                    let elapsed = max(1, Date().timeIntervalSince(p.since))
                    Text("\(ByteCount.format(p.bytes))\(p.total > 0 ? " of \(ByteCount.format(p.total))" : "") · \(p.files)\(p.count > 0 ? " of \(p.count)" : "") files · \(ByteCount.format(UInt64(Double(p.bytes) / elapsed)))/s")
                        .font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
                }
            }
            if p.total > 0 { Bar(fraction: Double(p.bytes) / Double(p.total), color: Theme.accent) } else { ProgressView().progressViewStyle(.linear).controlSize(.small).tint(Theme.accent) }
        }
        .padding(12).raised()
    }

    private func said(_ m: String, _ n: SyncModel.Now) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(m).font(Theme.ui(12, .semibold)).foregroundStyle(n.failed ? Theme.error : Theme.ok).textSelection(.enabled)
            ForEach(Array(n.failures.prefix(5).enumerated()), id: \.offset) { _, f in
                Text("\(f.side.rawValue.uppercased())  \(f.path): \(f.detail)").font(Theme.mono(10.5)).foregroundStyle(Theme.t2).textSelection(.enabled)
            }
            if n.failures.count > 5 { Text("and \(n.failures.count - 5) more (Runs)").foregroundStyle(Theme.t2) }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12).raised()
    }

    private func bar(_ s: SyncSheet, _ stale: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(SyncSheet.Show.allCases, id: \.self) { f in
                let on = sync.show == f
                Button { sync.show = f } label: {
                    Text(f == .questions ? "\(f.title) (\(s.toDecide))" : f.title).font(Theme.ui(11.5))
                        .foregroundStyle(on ? Theme.t1 : Theme.t2).padding(.horizontal, 10).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 6).fill(on ? Theme.rgb(0x3A3350) : .clear))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Theme.accent : Theme.rgb(0x333333)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 8)
            if stale { Text("Compare again: the settings or the files changed").font(Theme.ui(11)).foregroundStyle(Theme.warn).lineLimit(1) }
            TextField("Find", text: $sync.search).textFieldStyle(.roundedBorder).frame(width: 130).help("A name or part of one. Several: Salt Harbour; Low Tide")
        }
        .lineLimit(1).padding(.horizontal, 14).padding(.bottom, 10)
    }

    static let action: CGFloat = 128, size: CGFloat = 70
    /// One choice for all the ticked lines.
    private func together(_ s: SyncSheet, _ shown: [Int]) -> some View {
        let hidden = s.picked.subtracting(shown).count, n = s.picked.count
        let size = s.picked.reduce(UInt64(0)) { $0 + max(s.item($1).sizeA ?? 0, s.item($1).sizeB ?? 0) }
        return HStack(spacing: 10) {
            Text("\(n) \(n == 1 ? "file" : "files") ticked, \(ByteCount.format(size))").font(Theme.ui(12, .semibold))
            if hidden > 0 { Text("\(hidden) of them not shown here").font(Theme.ui(11)).foregroundStyle(Theme.warn) }
            Spacer(minLength: 8)
            Menu("Set all to…") {
                ForEach(s.pickedChoices, id: \.title) { c in
                    Button(c.count == n ? c.title : "\(c.title) (\(c.count) of \(n))") { sync.choose(c.title, s.picked.sorted(), task.id) }
                }
            }
            .fixedSize()
            Button("Untick") { sync.unpick(task.id) }.buttonStyle(ConsoleButtonStyle(small: true))
        }
        .lineLimit(1).padding(.horizontal, 14).padding(.bottom, 10)
    }

    private func header(_ s: SyncSheet, _ shown: [Int]) -> some View {
        HStack(spacing: 10) {
            SyncTick(sheet: s, lines: shown, label: "Tick all the lines shown") { sync.pick(shown, task.id) }
            Caps("On A").frame(maxWidth: .infinity, alignment: .leading)
            Caps("Will do").frame(width: Self.action)
            Caps("On B").frame(maxWidth: .infinity, alignment: .leading)
            Caps("Size").frame(width: Self.size, alignment: .trailing)
        }
        .padding(.horizontal, 14).frame(height: 26).background(Theme.rgb(0x171717))
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    @ViewBuilder private func list(_ s: SyncSheet, _ groups: [SyncSheet.Group]) -> some View {
        if groups.isEmpty {
            Text(s.groups.isEmpty ? "The two sides are the same." : "Nothing here.").foregroundStyle(Theme.t2).frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(groups) { g in
                        SyncLine(sheet: s, lines: g.lines, pick: { sync.pick(g.lines, task.id) }, open: open.contains(g.id), toggle: g.lines.count > 1 ? { if open.remove(g.id) == nil { open.insert(g.id) } } : nil) { sync.choose($0, g.lines, task.id) }
                        if g.lines.count > 1, open.contains(g.id) {
                            ForEach(g.lines, id: \.self) { i in SyncLine(sheet: s, lines: [i], pick: { sync.pick([i], task.id) }, inside: true) { sync.choose($0, [i], task.id) } }
                        }
                    }
                }
            }
        }
    }
}

/// Whether lines are ticked: all, some or none.
private struct SyncTick: View {
    let sheet: SyncSheet
    let lines: [Int]
    let label: String
    let pick: () -> Void
    var body: some View {
        let n = lines.reduce(0) { $0 + (sheet.picked.contains($1) ? 1 : 0) }, all = n > 0 && n == lines.count
        Button(action: pick) {
            Image(systemName: all ? "checkmark.square.fill" : n > 0 ? "minus.square.fill" : "square").font(.system(size: 13))
                .foregroundStyle(n > 0 ? Theme.accent : Theme.t2).frame(width: 16, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(lines.isEmpty).help(label).accessibilityLabel(label).accessibilityValue(all ? "ticked" : n > 0 ? "some ticked" : "not ticked")
    }
}

/// One line of the plan, or several that say the same of one folder.
private struct SyncLine: View {
    let sheet: SyncSheet
    let lines: [Int]
    let pick: () -> Void
    var inside = false
    var open = false
    var toggle: (() -> Void)?
    let choose: (String) -> Void

    var body: some View {
        let i = sheet.item(lines[0]), all = sheet.choices(lines[0])
        let titles = Set(lines.prefix(200).map { sheet.choice($0).title }), title = titles.count == 1 ? titles.first! : "Several"
        let after = lines.count == 1 ? sheet.choice(lines[0]).items.first ?? i : i
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                SyncTick(sheet: sheet, lines: lines, label: lines.count == 1 ? "Tick this line" : "Tick these \(lines.count) files", pick: pick)
                HStack(spacing: 5) {
                    if let toggle {
                        Button(action: toggle) { Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold)).frame(width: 14, height: 20).contentShape(Rectangle()) }
                            .buttonStyle(.plain).foregroundStyle(Theme.t2).accessibilityLabel(open ? "Close the folder" : "Show its files")
                    }
                    path(after.a ?? i.a, .a, after.action)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                menu(title, all)
                path(after.b ?? i.b, .b, after.action).frame(maxWidth: .infinity, alignment: .leading)
                Text(size).font(Theme.mono(10.5)).foregroundStyle(Theme.t2).frame(width: SyncPlanView.size, alignment: .trailing)
            }
            if !inside, let w = why(i) { Text(w).font(Theme.ui(11)).foregroundStyle(Theme.t2.opacity(0.9)).padding(.leading, toggle == nil ? 26 : 45) }
        }
        .padding(.horizontal, 14).padding(.leading, inside ? 19 : 0).padding(.vertical, inside ? 5 : 8)
        .background(inside ? Theme.rgb(0x161616) : .clear)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.rgb(0x242424)).frame(height: 1) }
    }

    private var size: String {
        let n = lines.reduce(UInt64(0)) { $0 + max(sheet.item($1).sizeA ?? 0, sheet.item($1).sizeB ?? 0) }
        return [.folderOnA, .folderOnB, .emptyFolderOnA, .emptyFolderOnB].contains(sheet.item(lines[0]).action) ? "folder" : ByteCount.format(n)
    }
    private func path(_ p: String?, _ s: SyncSide, _ action: SyncDocument.Action) -> some View {
        let folder = p.flatMap { x in x.lastIndex(of: "/").map { String(x[..<$0]) + "/" } } ?? ""
        let text = p.map { lines.count > 1 ? (folder.isEmpty ? "" : folder + "  ") + "\(lines.count) files" : $0 } ?? "–"
        // Where something is written.
        let new = s == .a ? [.copyBToA, .renameOnA, .replaceOnA, .folderOnA].contains(action) : [.copyAToB, .renameOnB, .replaceOnB, .folderOnB].contains(action)
        let gone = action == (s == .a ? .goneFromA : .goneFromB)     // it was there
        return Text(text).strikethrough(gone).font(Theme.mono(11)).foregroundStyle(p == nil || gone ? Theme.t3 : new ? Theme.accent : Theme.t1).lineLimit(3).truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).help(p ?? "")
    }
    private func menu(_ title: String, _ all: [SyncChoice]) -> some View {
        let ask = title.hasPrefix("Decide"), remove = title.hasPrefix("Remove"), quiet = title.hasPrefix("Skip") || title.hasPrefix("Leave") || title == "Recognised"
        let bg = ask ? Theme.warn : remove ? Theme.rgb(0x4A2320) : quiet ? Theme.b4 : Theme.rgb(0x3A3350)
        let fg = ask ? Theme.rgb(0x1D1300) : remove ? Theme.rgb(0xFF9A92) : quiet ? Theme.rgb(0xB4B4B4) : Theme.rgb(0xD8CDFF)
        return Menu {
            ForEach(all) { c in Button(c.title) { choose(c.title) } }
        } label: {
            Text(title).font(Theme.ui(11, .semibold)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(fg).padding(.horizontal, 6)
                .frame(width: SyncPlanView.action, height: 26).background(RoundedRectangle(cornerRadius: 6).fill(bg)).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).frame(width: SyncPlanView.action)
    }
    private func why(_ i: SyncDocument.Item) -> String? {
        if let w = i.why { return w.prefix(1).uppercased() + w.dropFirst() + "." }
        func name(_ p: String?) -> String { (p.map { ($0 as NSString).lastPathComponent }) ?? "" }
        let moved = i.a?.precomposedStringWithCanonicalMapping.lowercased() != i.b?.precomposedStringWithCanonicalMapping.lowercased()
        switch i.action {
        case .copyAToB: return moved ? "Only on A. It goes into the folder that corresponds on B." : "Only on A."
        case .copyBToA: return moved ? "Only on B. It goes into the folder that corresponds on A." : "Only on B."
        case .namedDifferently: return "The same contents under two names or in two folders. Not copied."
        case .renameOnA, .renameOnB: return "Moved, not copied again."
        default: return nil
        }
    }
}

// MARK: - Archive and runs

private struct SyncArchiveView: View {
    @EnvironmentObject var sync: SyncModel
    let task: SyncTask
    @Binding var selected: String?
    @State private var find = ""

    var body: some View {
        let all = sync.state(task.id).archive, list = (all ?? []).filter { find.isEmpty || $0.path.localizedStandardContains(find) }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Find a file", text: $find).textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                Text(all == nil ? "Reading…" : "\(list.count) files, \(ByteCount.format(list.reduce(0) { $0 + $1.size })). What a sync replaces or removes stays here until its time is up.")
                    .font(Theme.ui(11.5)).foregroundStyle(Theme.t2)
                Spacer()
            }
            .padding(14)
            HStack(spacing: 12) {
                Caps("File").frame(maxWidth: .infinity, alignment: .leading); Caps("Why").frame(width: 80, alignment: .leading)
                Caps("Side").frame(width: 36); Caps("Archived").frame(width: 130, alignment: .leading); Caps("Size").frame(width: 80, alignment: .trailing)
            }
            .padding(.horizontal, 14).frame(height: 26).background(Theme.rgb(0x171717))
            if list.isEmpty { Text(all == nil ? "" : "Nothing in the archive.").foregroundStyle(Theme.t2).frame(maxHeight: .infinity) } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(list, id: \.key) { e in
                            Button { selected = e.key } label: {
                                HStack(spacing: 12) {
                                    Text(e.path).font(Theme.mono(11)).lineLimit(2).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                                    Text(e.why == .replaced ? "Replaced" : "Removed").foregroundStyle(Theme.t2).frame(width: 80, alignment: .leading)
                                    Text(e.side.rawValue.uppercased()).foregroundStyle(e.side == .a ? Theme.raid : Theme.nas).frame(width: 36)
                                    Text(SyncModel.day.string(from: e.archived)).foregroundStyle(Theme.t2).frame(width: 130, alignment: .leading)
                                    Text(ByteCount.format(e.size)).font(Theme.mono(10.5)).foregroundStyle(Theme.t2).frame(width: 80, alignment: .trailing)
                                }
                                .padding(.horizontal, 14).padding(.vertical, 9).background(selected == e.key ? Theme.rgb(0x262233) : .clear).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .overlay(alignment: .bottom) { Rectangle().fill(Theme.rgb(0x242424)).frame(height: 1) }
                        }
                    }
                }
            }
        }
        .onAppear { if all == nil { sync.loadArchive(task.id) } }
        .onChange(of: task.id) { selected = nil; sync.loadArchive(task.id) }
        .onChange(of: all == nil) { _, none in if none { sync.loadArchive(task.id) } }
    }
}

extension SyncArchive.Entry { var key: String { side.rawValue + "/" + id } }

private struct SyncRestorePane: View {
    @EnvironmentObject var sync: SyncModel
    let task: SyncTask
    let selected: String?
    var body: some View {
        let n = sync.state(task.id)
        VStack(alignment: .leading, spacing: 10) {
            if let e = n.archive?.first(where: { $0.key == selected }) {
                VStack(alignment: .leading, spacing: 5) {
                    Text((e.path as NSString).lastPathComponent).font(Theme.ui(13, .semibold))
                    Text("\(e.modified.map { "Modified \(SyncModel.day.string(from: $0)). " } ?? "")\(e.why == .replaced ? "Replaced" : "Removed") on \(e.side.rawValue.uppercased()).").foregroundStyle(Theme.t2)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading).raised()
                Group {
                    Button("Where it was, on \(e.side.rawValue.uppercased())") { sync.restore(e, task.id, to: .whereItWas) }
                    Button("On the other side, \(e.side.other.rawValue.uppercased())") { sync.restore(e, task.id, to: .otherSide) }
                    Button("In a folder of your choice…") { if let u = SyncPanels.folder("Copy it into this folder") { sync.restore(e, task.id, to: .folder(u)) } }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([SyncArchive(side: e.side, root: task.url(e.side)).url(e)]) }
                }
                .buttonStyle(ConsoleButtonStyle()).disabled(n.work != nil)
                Text("If a file is at that place now, it goes to the archive first.").foregroundStyle(Theme.t2)
            } else { Text("Choose a file to put it back.").foregroundStyle(Theme.t2) }
            if let m = n.message { Text(m).foregroundStyle(n.failed ? Theme.error : Theme.ok).textSelection(.enabled) }
        }
        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(14)
    }
}

private struct SyncRunsView: View {
    let runs: [SyncRecord]
    var body: some View {
        if runs.isEmpty { Text("It has not run yet.").foregroundStyle(Theme.t2).frame(maxHeight: .infinity) } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(runs) { r in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 12) {
                                Text(SyncModel.day.string(from: r.start)).font(Theme.mono(11)).foregroundStyle(Theme.t2).frame(width: 150, alignment: .leading)
                                Pill(text: r.kind == .check ? "Check" : r.stopped ? "Stopped" : r.ok ? "Done" : "Failed", style: r.ok ? .ok : r.stopped ? .warn : .error).frame(width: 70, alignment: .leading)
                                Text(r.summary).frame(maxWidth: .infinity, alignment: .leading)
                                Text(r.bytes > 0 ? ByteCount.format(r.bytes) : "").font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
                                Text(Duration.seconds(r.end.timeIntervalSince(r.start)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))).font(Theme.mono(10.5)).foregroundStyle(Theme.t2).frame(width: 90, alignment: .trailing)
                            }
                            ForEach(Array(r.details.enumerated()), id: \.offset) { _, d in Text(d).font(Theme.mono(10.5)).foregroundStyle(Theme.t2).textSelection(.enabled) }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .overlay(alignment: .bottom) { Rectangle().fill(Theme.rgb(0x242424)).frame(height: 1) }
                    }
                }
            }
        }
    }
}

// MARK: - Top and status bar

struct SyncTopButtons: View {
    @EnvironmentObject var sync: SyncModel
    @State private var confirming = false
    /// The plan the question is about.
    @State private var asked: Date?
    var body: some View {
        if let t = sync.task {
            let n = sync.state(t.id), ready = n.there.a && n.there.b && t.problems.isEmpty
            if n.work != nil {
                Button("Stop") { sync.stop(t.id) }.buttonStyle(ConsoleButtonStyle())
            } else {
                Button("Check both sides") { sync.check(t.id) }.buttonStyle(ConsoleButtonStyle()).disabled(!ready)
                    .help("Reads both sides whole and compares them. Changes nothing.")
                Button(n.sheet == nil ? "Compare" : "Compare again") { sync.compare(t.id) }.buttonStyle(ConsoleButtonStyle()).disabled(!ready)
                    .keyboardShortcut("r", modifiers: .command)
            }
            let q = n.sheet?.toDecide ?? 0
            Button(q > 0 ? "Sync, leave out \(q)" : "Sync") { if (n.sheet?.removals ?? 0) > 0 { asked = n.sheet?.made; confirming = true } else { sync.apply(t.id) } }
                .buttonStyle(ConsoleButtonStyle(primary: true)).keyboardShortcut(.return, modifiers: .command)
                .disabled(n.work != nil || n.sheet == nil || n.stale || !ready)
                .confirmationDialog("Remove \(n.sheet?.removals ?? 0) \(n.sheet?.removals == 1 ? "file" : "files")?", isPresented: $confirming) {
                    Button("Sync and Remove", role: .destructive) { sync.apply(t.id, made: asked) }
                } message: { Text("They go to the archive of their side, where they can be put back until their time is up (Safety).") }
        }
    }
}

struct SyncStatusBar: View {
    @EnvironmentObject var sync: SyncModel
    var body: some View {
        HStack(spacing: 16) {
            if let t = sync.task, let d = sync.state(t.id).sheet?.document {
                if let same = d.same, sync.state(t.id).sheet?.proposal == nil { Text("\(same) files already the same") }
                let r = d.items.filter { $0.action == .namedDifferently }.count
                if r > 0 { Text("\(r) recognised under another name or folder") }
            }
            Spacer()
            if let b = sync.busyText { Text(b) }
        }
        .font(Theme.ui(10.5)).foregroundStyle(Theme.t2).lineLimit(1).padding(.horizontal, 12).frame(height: 24).background(Theme.rgb(0x171717))
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}
