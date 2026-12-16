import SwiftUI
import ReplicaEngine
import ReplicaTape
import ReplicaCockpit

/// TAPE, laid out like OFFLOAD (Paul, 2026-12-07): what is archived on the left (films, Cockpit's
/// compositions, find & restore), one job per drive in the middle (lanes, seal, log), the drives on
/// the right as destination cards (and the catalogue). Settings, maintenance and Canister's import
/// are in Preferences › Tape.
struct TapeWorkspace: View {
    @EnvironmentObject var app: OffloadModel
    @EnvironmentObject var tape: TapeModel
    /// Snapshots: the tab of each side pane.
    var leftTab = 0
    var rightTab = 0

    var body: some View {
        HStack(spacing: 1) {
            ArchivePane(tab: leftTab).frame(width: 340)
            SessionsPane().frame(minWidth: 480, maxWidth: .infinity)
            DrivesPane(tab: rightTab).frame(width: 350)
        }
        .background(Theme.line)
        // Over TAPE only, not the window: OFFLOAD and COPY stay usable while it asks (or compares).
        .overlay { SameNameOverlay() }
        .onAppear { if tape.driveStates.values.allSatisfy({ $0.holds == .unknown && $0.activity == nil }) { tape.checkAllDrives() } }
    }
}

extension TapeModel {
    /// Where each film goes: its job's drives and tapes (running, waiting, finished), else the plan's.
    func destinations(of unit: String) -> (drives: [String], tapes: [String], job: TapeJob?) {
        if let j = jobs.first(where: { $0.kind != .restore && $0.items.contains { $0.name == unit } && $0.phase.isActive }) {
            return (j.drives, j.tapes, j)
        }
        if let s = writePlan.sessions.first(where: { $0.units.contains(unit) }) { return (s.drives, s.tapes, nil) }
        return ([], [], nil)
    }
}

// MARK: - Left: to archive, find & restore

struct ArchivePane: View {
    @EnvironmentObject var tape: TapeModel
    @State var tab: Int
    @State private var dropHover = false

    var body: some View {
        VStack(spacing: 0) {
            let total = tape.units.reduce(UInt64(0)) { $0 + $1.bytes }
            let findCount = tape.findTapes.count + tape.cockpitTapes.count
            PaneHeader(tabs: ["To archive", "Find & restore"], selected: $tab,
                       note: tab == 0 ? "\(tape.units.count) film\(tape.units.count == 1 ? "" : "s") · \(ByteCount.format(total))"
                                                     : "\(findCount) tape\(findCount == 1 ? "" : "s")")
            CatalogueNotice()
            if tab == 0 { toArchive } else { FindAndRestore() }
        }
        .background(Theme.b2)
        // A tape opened from the catalogue on the right shows here.
        .onChange(of: tape.restoreTabRequest) { _, _ in tab = 1 }
    }

    var toArchive: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if tape.cockpit != nil || !tape.compositions.isEmpty {
                    SectionLabel(title: "From Cockpit", note: "\(tape.compositions.count) composition\(tape.compositions.count == 1 ? "" : "s")")
                    ForEach(tape.compositions) { CompositionCard(c: $0) }
                    if tape.cockpit != nil {
                        Button("Refresh") { tape.fetchCompositions() }.buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 10).padding(.bottom, 4)
                    }
                }
                let held = tape.reportsHeldBack
                if !held.isEmpty {
                    SectionLabel(title: "Reports not taken by Cockpit", note: "\(held.count)")
                    ForEach(held, id: \.id) { p in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Composition \(p.id)").font(Theme.ui(11.5, .semibold))
                                Text(p.refused.map { "Refused: \($0)" } ?? "Not authorised (\(p.unauthorised ?? "")): check the planner token in Settings › Tape")
                                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Button("Send again") { tape.sendReportAgain(p.id) }.buttonStyle(ConsoleButtonStyle(small: true))
                                .disabled(tape.cockpit == nil)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 3)
                    }
                }
                SectionLabel(title: "Films", note: "never split across tapes")
                ForEach(tape.units) { FilmCard(u: $0) }
                Text("Drop folders to archive (films, shoot days)")
                    .font(Theme.ui(11)).foregroundStyle(dropHover ? Theme.accent : Theme.t3)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(RoundedRectangle(cornerRadius: 8).strokeBorder(dropHover ? Theme.accent : Theme.rgb(0x333333), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .dropDestination(for: URL.self) { urls, _ in tape.addUnits(urls); return !urls.isEmpty } isTargeted: { dropHover = $0 }
                HStack {
                    Spacer()
                    Button("Browse…") {
                        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
                        p.prompt = "Add to archive"
                        if p.runModal() == .OK { tape.addUnits(p.urls) }
                    }
                    .buttonStyle(ConsoleButtonStyle(small: true)).help("Choose folders to archive")
                }
                .padding(.horizontal, 10).padding(.bottom, 4)
                if !tape.unitsToPlan.isEmpty { PlanSummary() }
            }
        }
    }
}

/// The catalogue's opening, or why it is not open (both panes need it).
struct CatalogueNotice: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        if let status = tape.catalogueStatus {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(status).font(Theme.ui(11.5)).foregroundStyle(Theme.t2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        if let problem = tape.catalogueProblem {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.error)
                Text(problem).font(Theme.ui(11.5)).foregroundStyle(Theme.t1).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if tape.catalog == nil {
                    Button("Try again") { tape.openCatalogue() }.buttonStyle(ConsoleButtonStyle(small: true))
                }
            }
            .padding(12).background(Theme.error.opacity(0.10))
        }
    }
}

struct CompositionCard: View {
    @EnvironmentObject var tape: TapeModel
    let c: CockpitBridge.Composition
    var body: some View {
        let chosen = tape.fromComposition?.id == c.id
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                TapeCardIcon(system: "list.bullet")
                VStack(alignment: .leading, spacing: 1) {
                    Text(c.name).font(Theme.ui(12.5, .semibold)).lineLimit(1)
                    Text("\(c.author.map { "\($0) · " } ?? "")\(c.items.count) film\(c.items.count == 1 ? "" : "s") · prepared in Cockpit")
                        .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(1)
                }
                Spacer(minLength: 4)
                Pill(text: "Cockpit", style: .accent)
            }
            HStack {
                Text(chosen ? "\(tape.writeMode.title.lowercased()) · \(tape.writePlan.sessions.count) session\(tape.writePlan.sessions.count == 1 ? "" : "s")" : "click to plan it")
                Spacer()
                Text(ByteCount.format(c.bytes))
            }
            .font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .raised()
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(chosen ? Theme.accent : .clear, lineWidth: 1.5))
        .padding(.horizontal, 10).padding(.bottom, 8)
        .contentShape(Rectangle())
        .onTapGesture { tape.use(c) }
        .help("Plan this composition: its films replace the list below")
    }
}

struct TapeCardIcon: View {
    let system: String
    var body: some View {
        Image(systemName: system).font(.system(size: 12)).foregroundStyle(Theme.t2)
            .frame(width: 26, height: 26).background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x2C2C2C)))
    }
}

/// A film: where it is read from, and the drive and tape the plan (or its job) gives it.
struct FilmCard: View {
    @EnvironmentObject var tape: TapeModel
    let u: TapeSession.Unit
    var body: some View {
        let dest = tape.destinations(of: u.name)
        let pathOK = (try? TapePath.validate(u.pathOnTape)) != nil
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                TapeCardIcon(system: u.isMerged ? "square.stack" : "folder")
                VStack(alignment: .leading, spacing: 1) {
                    Text(u.name).font(Theme.ui(12.5, .semibold)).lineLimit(1)
                    // A merged item: each folder it is read from (one folder on the tape).
                    ForEach(u.sources, id: \.self) { src in
                        Text((u.isMerged ? "+ " : "") + src.path).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle).help(src.path)
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    if u.isMerged { Pill(text: "Merged", style: .accent).help("\(u.sources.count) folders written as one folder on the tape") }
                    if u.name != u.source.lastPathComponent && !tape.isFromComposition(u) {
                        Pill(text: "Renamed", style: .neutral).help("On the tape as “\(u.name)”; the folder keeps its name")
                    }
                    ForEach(dest.drives, id: \.self) { d in DrivePill(drive: d) }
                    if dest.drives.isEmpty { Pill(text: tape.writePlan.leftOver.contains(u.name) ? "Later" : "—", style: .neutral) }
                }
                .fixedSize()
            }
            HStack {
                Text(dest.tapes.isEmpty ? "no tape yet" : dest.tapes.count == 1 ? "→ \(dest.tapes[0]):/\(u.pathOnTape)" : "→ /\(u.pathOnTape) on \(dest.tapes.count) tapes")
                    .foregroundStyle(pathOK ? Theme.t2 : Theme.error).lineLimit(1).truncationMode(.middle)
                    .help(pathOK ? "Folder on the tape" : "Not a plain folder path on the tape: this film will be refused")
                Spacer()
                Text(u.bytes > 0 ? ByteCount.format(u.bytes) : "…")
            }
            .font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .raised()
        .padding(.horizontal, 10).padding(.bottom, 8)
        .contextMenu {
            Button("Remove") { tape.units.removeAll { $0.id == u.id } }.disabled(dest.job != nil)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(u.sources) }
        }
        .overlay(alignment: .topTrailing) {
            if dest.job == nil {
                Button { tape.units.removeAll { $0.id == u.id } } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(Theme.t3).padding(.trailing, 14).padding(.top, 2).help("Remove from the list")
            }
        }
    }
}

struct DrivePill: View {
    let drive: String
    var dim = false
    var body: some View {
        Text("DRIVE \(drive)").font(.system(size: 9, weight: .semibold)).tracking(0.5)
            .padding(.horizontal, 5).padding(.vertical, 3)
            .foregroundStyle(dim ? Theme.t2 : Theme.lto)
            .background(RoundedRectangle(cornerRadius: 3).fill(dim ? Theme.rgb(0x2C2C2C) : Theme.lto.opacity(0.18)))
    }
}

/// PLAN: each tape of the plan with its drive, size and films; what waits for later.
struct PlanSummary: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        let p = tape.writePlan
        let count = Set(p.sessions.flatMap(\.tapes)).count
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(title: "Plan", note: "\(tape.writeMode.title.lowercased()) · \(count) tape\(count == 1 ? "" : "s")")
            ForEach(p.sessions) { s in
                ForEach(Array(zip(s.tapes, s.drives).enumerated()), id: \.offset) { i, x in
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(s.isReady ? Theme.lto : Theme.lto.opacity(0.4)).frame(width: 8, height: 8)
                        Text(x.0).font(Theme.mono(10.5, .semibold)).foregroundStyle(Theme.t1)
                        Text("drive \(x.1) · \(ByteCount.format(s.bytes)) · \(s.units.count) film\(s.units.count == 1 ? "" : "s")\(s.isNew[i] ? " · new" : "")")
                            .font(Theme.mono(10.5)).foregroundStyle(Theme.t2).lineLimit(1)
                    }
                }
            }
            if let why = p.problem {
                Text(why).font(Theme.ui(10.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(p.leftOver, id: \.self) { u in
                let size = tape.units.first { $0.name == u }?.bytes ?? 0
                Text(size > LTOGeneration.usable(tape.settings.generation)
                     ? "✗ \(u) is larger than a whole LTO-\(tape.settings.generation): split it into folders first."
                     : "\(u): next session (no room on these tapes)")
                    .font(Theme.ui(10.5)).foregroundStyle(size > LTOGeneration.usable(tape.settings.generation) ? Theme.error : Theme.t3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 10)
    }
}

/// Find & restore (Paul, 2026-12-08: "la bonne pratique c'est de montrer les dossiers présents sur
/// la bande"): the tapes; a tape opened shows its folders, like the Finder; a search shows each
/// matching folder once. Folders are ticked whole; a restore per tape, folders kept as they are.
struct FindAndRestore: View {
    @EnvironmentObject var tape: TapeModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.t3)
                TextField(tape.browseTape.map { "Search \($0)" } ?? "Search every tape: film, folder, clip", text: $tape.query)
                    .textFieldStyle(.plain).onSubmit { tape.searchSoon(delay: 0) }
                if !tape.query.isEmpty {
                    Button { tape.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.t3) }.buttonStyle(.plain)
                }
            }
            .font(Theme.ui(12)).padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x121212)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2A2A2A))))
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, tape.browseTape == nil ? 6 : 4)
            .onChange(of: tape.query) { _, _ in tape.searchSoon() }
            if let i = tape.indexing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Preparing the search: \(i.done) of \(i.total) tape\(i.total == 1 ? "" : "s"). Tapes not ready yet are searched more slowly.")
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.bottom, 4)
            }
            if let t = tape.browseTape { RestorePathBar(tapeName: t) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !tape.query.trimmingCharacters(in: .whitespaces).isEmpty { searchResults }
                    else if let t = tape.browseTape { folderContents(t) }
                    else { tapeList }
                }
            }
            RestoreFooter()
        }
    }

    @ViewBuilder var tapeList: some View {
        let own = tape.findTapes
        if tape.cockpit != nil && !tape.cockpitLive { CockpitImportRow() }
        if tape.cockpitLive || tape.cockpitLiveProblem != nil {
            SectionLabel(title: "Cockpit", note: "\(tape.cockpitTapes.count)")
            CockpitLiveRow()
            ForEach(tape.cockpitTapes, id: \.name) { t in RestoreTapeRow(t: t) }
        }
        SectionLabel(title: tape.cockpitLive ? "This Mac's catalogue" : "Tapes", note: "\(own.count)")
        ForEach(own, id: \.name) { t in RestoreTapeRow(t: t) }
        if tape.cockpitLive && own.isEmpty {
            Text("No tape AlphaReplica wrote or read yet.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
        } else if own.isEmpty {
            Text(tape.cockpit != nil
                 ? "No tape in the catalogue yet. Import Cockpit's catalogue above to restore the tapes it knows."
                 : "No tape in the catalogue yet. Tapes Canister wrote: Preferences › Tape › Import Canister's catalogues.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder func folderContents(_ name: String) -> some View {
        if tape.isLive(name) {
            if let l = tape.liveListing(name, tape.browsePath) {
                ForEach(l.folders, id: \.path) { f in RestoreFolderRow(tapeName: name, folder: f, showTape: false) }
                ForEach(l.files, id: \.path) { f in RestoreFileRow(row: f, showTape: false) }
                if l.folders.isEmpty && l.files.isEmpty {
                    Text("Cockpit lists nothing here.").font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
                }
            } else if let why = tape.liveFolderProblems[name + "\u{1}" + tape.browsePath] {
                VStack(alignment: .leading, spacing: 8) {
                    Text(why).font(Theme.ui(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    Button("Try again") { tape.loadLiveFolder(name, tape.browsePath) }.buttonStyle(ConsoleButtonStyle(small: true))
                }
                .padding(14)
            } else {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Asking Cockpit what \(tape.browsePath.isEmpty ? name : (tape.browsePath as NSString).lastPathComponent) holds…") }
                    .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
            }
        } else if let tree = tape.trees[name] {
            let folders = tree.folders(in: tape.browsePath), files = tree.files(in: tape.browsePath)
            ForEach(folders, id: \.path) { f in RestoreFolderRow(tapeName: name, folder: f, showTape: false) }
            ForEach(files, id: \.path) { f in RestoreFileRow(row: f, showTape: false) }
            if folders.isEmpty && files.isEmpty {
                Text(tree.folder(tape.browsePath) == nil ? "The catalogue lists nothing here." : "Empty folder.")
                    .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
            }
        } else {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading \(name)'s folders from the catalogue…") }
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
        }
    }

    @ViewBuilder var searchResults: some View {
        let tapes = tape.tapesMatchingQuery, hits = tape.searchHits
        if !tapes.isEmpty {
            SectionLabel(title: "Tapes", note: "\(tapes.count)")
            ForEach(tapes, id: \.name) { t in RestoreTapeRow(t: t) }
        }
        if !hits.folders.isEmpty {
            SectionLabel(title: "Folders", note: "\(hits.folders.count)")
            ForEach(hits.folders, id: \.self) { h in
                let tot = tape.itemTotals[.init(tape: h.tape, path: h.path, isFolder: true)]
                RestoreFolderRow(tapeName: h.tape, folder: .init(name: h.name, path: h.path, bytes: tot?.bytes ?? 0, files: tot?.files ?? 0),
                                 showTape: tape.browseTape == nil)
            }
        }
        if !hits.files.isEmpty {
            SectionLabel(title: "Files", note: "\(hits.files.count)")
            ForEach(hits.files, id: \.self) { f in RestoreFileRow(row: f, showTape: tape.browseTape == nil) }
        }
        if !tape.searchCut.isEmpty {
            Text("So many files match on \(tape.searchCut.joined(separator: ", ")) that only the first \((tape.browseTape == nil ? TapeModel.perTapeLimit : TapeModel.searchLimit).formatted()) of \(tape.searchCut.count == 1 ? "it" : "each") are shown. Open the tape, or search a longer name.")
                .font(Theme.ui(11)).foregroundStyle(Theme.warn).padding(12).fixedSize(horizontal: false, vertical: true)
        }
        if tape.cockpitSearchMore {
            Text("Cockpit has more matches than the first \(TapeModel.liveSearchLimit.formatted()) shown. Search a longer name, or open the tape.")
                .font(Theme.ui(11)).foregroundStyle(Theme.warn).padding(12).fixedSize(horizontal: false, vertical: true)
        }
        if let why = tape.cockpitSearchProblem {
            Text(why).font(Theme.ui(11)).foregroundStyle(Theme.warn).padding(12).fixedSize(horizontal: false, vertical: true)
        }
        if tape.searchTooShort {
            Text("Type at least 3 characters to search the files of every tape.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
        } else if tape.searching && hits.folders.isEmpty && hits.files.isEmpty {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Searching…") }
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
        } else if tapes.isEmpty && hits.folders.isEmpty && hits.files.isEmpty {
            Text(tape.browseTape.map { "Nothing on \($0) matches." } ?? "Nothing in the catalogue matches.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
        }
    }
}

/// Tapes › TAPE › folder › folder: each part opens that level.
struct RestorePathBar: View {
    @EnvironmentObject var tape: TapeModel
    let tapeName: String
    var body: some View {
        let parts = tape.browsePath.split(separator: "/").map(String.init)
        HStack(spacing: 4) {
            Button { tape.closeTape() } label: { Image(systemName: "chevron.left"); Text("Tapes") }
                .buttonStyle(.plain).foregroundStyle(Theme.accent)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    sep
                    crumb(tapeName, path: "", last: parts.isEmpty, mono: true)
                    ForEach(Array(parts.enumerated()), id: \.offset) { i, p in
                        sep
                        crumb(p, path: parts[...i].joined(separator: "/"), last: i == parts.count - 1)
                    }
                }
            }
            .defaultScrollAnchor(.trailing)
        }
        .font(Theme.ui(11)).padding(.horizontal, 12).frame(height: 24)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
    var sep: some View { Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.t3) }
    func crumb(_ text: String, path: String, last: Bool, mono: Bool = false) -> some View {
        Button { tape.openTape(tapeName, at: path) } label: {
            Text(text).font(mono ? Theme.mono(11, .semibold) : Theme.ui(11, last ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(last ? Theme.t1 : Theme.t2)
        }.buttonStyle(.plain)
    }
}

/// How a catalogue tape's origin is named (pills, drive cards).
enum TapeOrigin {
    static func label(_ origin: String) -> String {
        switch origin {
        case "replica": return "Replica"
        case "canister": return "Canister"
        case "cockpit", CockpitLive.origin: return "Cockpit"
        default: return origin.capitalized
        }
    }
}

/// FIND & RESTORE, when Cockpit answers live (docs/bridge.md § 1c): its tapes are searched and browsed
/// in Cockpit itself. What it says when it cannot be reached; the copy imported before, leaving.
struct CockpitLiveRow: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        HStack(spacing: 8) {
            Pill(text: "Live", style: tape.cockpitLiveProblem == nil ? .accent : .neutral)
            Text(status)
                .font(Theme.ui(10.5)).foregroundStyle(tape.cockpitLiveProblem == nil ? Theme.t3 : Theme.warn)
                .lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 4)
            Button("Refresh") { tape.refreshCockpitLive(force: true) }
                .help("List Cockpit's tapes again")
        }
        .buttonStyle(ConsoleButtonStyle(small: true))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
    var status: String {
        if let why = tape.cockpitLiveProblem { return why }
        if let r = tape.removingCockpitCopy { return "Removing the copy of Cockpit's catalogue from this Mac: \(r.done) of \(r.total) tapes" }
        return "Searched and browsed in Cockpit, the reference"
    }
}

/// FIND & RESTORE, when a Cockpit address is set: Cockpit's catalogue of tapes, imported in one click
/// (docs/bridge.md § 1b), so a tape AlphaReplica never wrote can be restored.
struct CockpitImportRow: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        HStack(spacing: 8) {
            Pill(text: "Cockpit", style: .accent)
            Text(tape.cockpitImportStop != nil
                 ? (tape.importing ?? "")
                 : tape.lastCockpitImport.map { "Imported at \(TapeJobRow.hm.string(from: $0))" } ?? "Tapes and hashes from Cockpit")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if tape.cockpitImportStop != nil {
                Button("Stop") { tape.stopCockpitImport() }
            } else {
                Button("Import") { tape.importCockpitCatalogue() }
                    .disabled(tape.importing != nil)
                    .help("Import Cockpit's catalogue of LTO tapes: only the tapes whose catalogue changed are read again")
            }
        }
        .buttonStyle(ConsoleButtonStyle(small: true))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

/// A box to tick: on, inside a ticked folder (dimmed), partly (something inside), off.
struct TickBox: View {
    let state: RestoreSelection.State
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: state == .on ? "checkmark.square.fill" : state == .inherited ? "checkmark.square" : state == .partial ? "minus.square.fill" : "square")
                .font(.system(size: 13))
                .foregroundStyle(state == .off ? Theme.t3 : state == .inherited ? Theme.accent.opacity(0.5) : Theme.accent)
        }
        .buttonStyle(.plain).disabled(state == .inherited)
        .help(state == .inherited ? "Restored with the folder ticked above it" : "")
    }
}

struct RestoreTapeRow: View {
    @EnvironmentObject var tape: TapeModel
    let t: TapeCatalog.Tape
    var body: some View {
        let item = RestoreSelection.Item(tape: t.name, path: "", isFolder: true)
        let place = tape.whereIs(t.name)
        HStack(spacing: 9) {
            TickBox(state: tape.restoreSelection.state(tape: t.name, path: "", isFolder: true)) { tape.toggle(item) }
            RoundedRectangle(cornerRadius: 2).fill(place?.inDrive == true ? Theme.lto : Theme.rgb(0x5A5A5A)).frame(width: 6, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(t.name).font(Theme.mono(11.5, .semibold)).lineLimit(1)
                    Pill(text: TapeOrigin.label(t.origin), style: t.origin == "replica" ? .accent : .neutral)
                }
                Text("\(t.fileCount.formatted()) file\(t.fileCount == 1 ? "" : "s") · \(ByteCount.format(t.used))\(place.map { " · \($0.text)" } ?? "")")
                    .font(Theme.ui(10)).foregroundStyle(place?.inDrive == true ? Theme.lto : Theme.t3).lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.t3)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { tape.openTape(t.name) }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

struct RestoreFolderRow: View {
    @EnvironmentObject var tape: TapeModel
    let tapeName: String
    let folder: TapeTree.Folder
    let showTape: Bool
    var body: some View {
        let item = RestoreSelection.Item(tape: tapeName, path: folder.path, isFolder: true)
        let parent = (folder.path as NSString).deletingLastPathComponent
        let inSearch = !tape.query.trimmingCharacters(in: .whitespaces).isEmpty
        HStack(spacing: 9) {
            TickBox(state: tape.restoreSelection.state(tape: tapeName, path: folder.path, isFolder: true)) { tape.toggle(item) }
            Image(systemName: "folder.fill").font(.system(size: 13)).foregroundStyle(Theme.raid)
            VStack(alignment: .leading, spacing: 1) {
                // In a search the folder above tells two RUSHES apart: it leads, cut from the left if long.
                (Text(inSearch && !parent.isEmpty ? parent + " / " : "").foregroundColor(Theme.t2)
                 + Text(folder.name).font(Theme.ui(12, .semibold)))
                    .font(Theme.ui(12, .medium)).lineLimit(1).truncationMode(.head)
                Text([showTape ? tapeName : nil,
                      folder.files > 0 ? "\(folder.files.formatted()) file\(folder.files == 1 ? "" : "s") · \(ByteCount.format(folder.bytes))" : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(Theme.ui(10)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.t3)
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture { tape.openTape(tapeName, at: folder.path) }
        .help(folder.path)
    }
}

struct RestoreFileRow: View {
    @EnvironmentObject var tape: TapeModel
    let row: TapeCatalog.FileRow
    let showTape: Bool
    var body: some View {
        let item = RestoreSelection.Item(tape: row.tape, path: row.path, isFolder: false)
        let state = tape.restoreSelection.state(tape: row.tape, path: row.path, isFolder: false)
        let parent = (row.path as NSString).deletingLastPathComponent
        HStack(spacing: 9) {
            TickBox(state: state) { tape.toggle(item) }
            Image(systemName: "doc").font(.system(size: 12)).foregroundStyle(Theme.t3).frame(width: 15)
            VStack(alignment: .leading, spacing: 1) {
                Text((row.path as NSString).lastPathComponent).font(Theme.mono(11)).lineLimit(1).truncationMode(.middle)
                if showTape || !tape.query.isEmpty {
                    Text([showTape ? row.tape : nil, parent.isEmpty ? nil : parent].compactMap { $0 }.joined(separator: " · "))
                        .font(Theme.ui(10)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            Text(ByteCount.format(row.size)).font(Theme.mono(10)).foregroundStyle(Theme.t3)
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { if state != .inherited { tape.toggle(item) } }
        .contextMenu { Button("Show in its folder") { tape.openTape(row.tape, at: parent) } }
        .help(row.path)
    }
}

/// What is ticked, and Restore….
struct RestoreFooter: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        let sel = tape.restoreSelection
        HStack(alignment: .center, spacing: 8) {
            if sel.isEmpty {
                Text("Tick folders or files to restore. Each tape is read where it is, or asked for, then ejected.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
            } else {
                let s = tape.selectionSummary
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(s.files.formatted()) file\(s.files == 1 ? "" : "s") · \(ByteCount.format(s.bytes))")
                        .font(Theme.mono(11, .semibold)).foregroundStyle(Theme.t1)
                    Text(s.tapes.count == 1 ? "from \(s.tapes[0])" : "from \(s.tapes.count) tapes, one after the other: \(s.tapes.joined(separator: ", "))")
                        .font(Theme.ui(10)).foregroundStyle(Theme.t3).lineLimit(2)
                }
                Spacer(minLength: 4)
                Button("Clear") { tape.restoreSelection.removeAll() }.buttonStyle(ConsoleButtonStyle(small: true))
            }
            if sel.isEmpty { Spacer(minLength: 4) }
            Button("Restore…") {
                let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                p.prompt = "Restore here"
                p.message = "Each folder is restored with the folders above it on the tape (FILM_A/RUSHES), under the folder chosen."
                if p.runModal() == .OK, let u = p.url { tape.restoreSelected(to: u) }
            }
            .buttonStyle(ConsoleButtonStyle(primary: !sel.isEmpty, small: true)).disabled(sel.isEmpty)
        }
        .padding(10).overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

// MARK: - Middle: sessions and log

struct SessionsPane: View {
    @EnvironmentObject var tape: TapeModel
    @State private var logTab = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Caps("Sessions", size: 10, color: Theme.t1)
                    .frame(height: 28)
                    .overlay(alignment: .bottom) { Rectangle().fill(Theme.accent).frame(height: 2) }
                Spacer(minLength: 0)
                ModeControl()
            }
            .padding(.horizontal, 12).frame(height: 28).background(Theme.b3)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
            let planned = tape.writePlan.sessions
            if tape.jobs.isEmpty && planned.isEmpty {
                EmptySessions()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(tape.jobs.filter(\.phase.isActive)) { TapeJobRow(job: $0) }
                        ForEach(planned) { PlannedRow(s: $0) }
                        ForEach(tape.jobs.filter { !$0.phase.isActive }) { TapeJobRow(job: $0) }
                    }
                }
                if tape.jobs.contains(where: { !$0.phase.isActive }) {
                    HStack { Spacer(); Button("Clear finished") { tape.clearFinished() }.buttonStyle(ConsoleButtonStyle(small: true)) }.padding(8)
                }
            }
            Spacer(minLength: 0)
            PaneHeader(tabs: ["Log"], selected: $logTab, note: "today")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(tape.log.reversed()) { l in
                        HStack(alignment: .top, spacing: 10) {
                            Text(LogView.time.string(from: l.date)).foregroundStyle(Theme.t3)
                            Text(l.text).foregroundStyle(l.level == .error ? Theme.error : l.level == .warning ? Theme.warn : Theme.t2).textSelection(.enabled)
                        }
                    }
                }
                .font(Theme.mono(10.5)).padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 170).background(Theme.rgb(0x161616))
        }
        .background(Theme.b2)
    }
}

/// One drive · Spread · Duplicate, as the draft's segmented control.
struct ModeControl: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        HStack(spacing: 2) {
            ForEach(TapeWriteMode.allCases) { m in
                let on = tape.writeMode == m
                Button { tape.writeMode = m } label: {
                    Text(m.title).font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .foregroundStyle(on ? Theme.t1 : Theme.t3)
                        .background(RoundedRectangle(cornerRadius: 4).fill(on ? Theme.b4 : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(m.help)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x121212)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2A2A2A))))
    }
}

struct EmptySessions: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "externaldrive.badge.timemachine").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.t3)
            Text(tape.units.isEmpty ? (tape.cockpit != nil ? "Drop the folders to archive on the left, or use a composition from Cockpit." : "Drop the folders to archive on the left.")
                                    : tape.writePlan.problem ?? "Check the drives on the right.")
                .font(Theme.ui(12.5)).foregroundStyle(Theme.t2).multilineTextAlignment(.center)
            Text("Every tape is read back and sealed with an ASC MHL before a film counts as archived.")
                .font(Theme.ui(11)).foregroundStyle(Theme.t3).multilineTextAlignment(.center)
            Spacer()
        }
        .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The phase on the right of a job's header.
struct PhaseText: View {
    let text: String
    let color: Color
    var body: some View { Text(text.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(0.8).foregroundStyle(color).lineLimit(1) }
}

func clock(_ left: Double?) -> String? {
    guard let left, left.isFinite else { return nil }
    let s = Int(left.rounded(.up))
    return String(format: "%02d:%02d LEFT", s / 3600, s / 60 % 60)
}

/// A session the plan proposes: what Start does.
struct PlannedRow: View {
    @EnvironmentObject var tape: TapeModel
    let s: PlannedSession
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Text(s.tapes.joined(separator: " + ")).font(Theme.ui(13, .semibold))
                ForEach(s.drives, id: \.self) { DrivePill(drive: $0, dim: true) }
                Text("\(s.units.count) film\(s.units.count == 1 ? "" : "s") · \(ByteCount.format(s.bytes))\(s.mode == .duplicate ? " · two copies" : "")\(s.isNew.contains(true) ? " · new tape" : "")")
                    .font(Theme.mono(11)).foregroundStyle(Theme.t3).lineLimit(1)
                Spacer()
                PhaseText(text: s.isReady ? "Ready · press Start" : "Insert a tape", color: s.isReady ? Theme.t3 : Theme.warn)
            }
            if s.mode == .duplicate {
                ForEach(Array(zip(s.drives, s.tapes).enumerated()), id: \.offset) { _, x in
                    LaneRow(swatch: Theme.rgb(0x555555), name: "Drive \(x.0) · \(x.1)", fraction: 0, color: Theme.lto, rate: nil, amount: ByteCount.format(s.bytes), state: "QUEUED", stateColor: Theme.t3)
                }
            } else {
                ForEach(s.units, id: \.self) { u in
                    LaneRow(swatch: Theme.rgb(0x555555), name: u, fraction: 0, color: Theme.lto, rate: nil,
                            amount: ByteCount.format(tape.units.first { $0.name == u }?.bytes ?? 0), state: "QUEUED", stateColor: Theme.t3)
                }
            }
            ForEach(s.missing, id: \.self) { m in
                Text(m).font(Theme.ui(11)).foregroundStyle(Theme.warn)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.b2)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

/// One lane: swatch, name, bar, rate, bytes, state.
struct LaneRow: View {
    let swatch: Color
    let name: String
    let fraction: Double
    let color: Color
    let rate: Double?
    let amount: String
    let state: String
    let stateColor: Color
    var striped = false
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 2).fill(swatch).frame(width: 8, height: 8)
                Text(name).lineLimit(1).truncationMode(.middle)
            }
            .frame(width: 190, alignment: .leading).foregroundStyle(Theme.t2).font(Theme.ui(11))
            Bar(fraction: fraction, color: color, height: 6, striped: striped)
            Text(rate.map { ByteCount.format(UInt64($0)) + "/s" } ?? "—").frame(width: 92, alignment: .trailing)
            Text(amount).frame(width: 160, alignment: .trailing).lineLimit(1)
            Text(state).font(.system(size: 9.5, weight: .semibold)).tracking(0.7).foregroundStyle(stateColor).frame(width: 74, alignment: .trailing)
        }
        .font(Theme.mono(11)).foregroundStyle(Theme.t2)
    }
}

/// A job: a write on one drive, a duplicate on two, a restore.
struct TapeJobRow: View {
    @EnvironmentObject var tape: TapeModel
    @ObservedObject var job: TapeJob

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            switch job.kind {
            case .restore: restore
            case .duplicate: duplicate
            case .write: write
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.b2)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    var header: some View {
        HStack(spacing: 10) {
            Text(job.title).font(Theme.ui(13, .semibold)).lineLimit(1)
            if job.kind == .restore && job.composition == nil && job.requestedBy != nil { Pill(text: "Cockpit", style: .accent) }
            ForEach(job.drives, id: \.self) { DrivePill(drive: $0, dim: !job.phase.isActive) }
            Text(sub).font(Theme.mono(11)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
            Spacer()
            PhaseText(text: phase.0, color: phase.1)
        }
    }

    var sub: String {
        switch job.kind {
        case .restore: return "\(job.requestedBy.map { "\($0) · " } ?? "")\(job.tapes[0]) → \(job.destination?.lastPathComponent ?? "")"
        case .duplicate: return "\(job.items.count) film\(job.items.count == 1 ? "" : "s") · \(ByteCount.format(job.bytes)) · two copies"
        case .write: return "\(job.items.count) film\(job.items.count == 1 ? "" : "s") · \(ByteCount.format(job.bytes))"
        }
    }

    var phase: (String, Color) {
        let left = clock(job.progress.compactMap(\.secondsLeft).max())
        func with(_ s: String) -> String { left.map { "\(s) · \($0)" } ?? s }
        switch job.phase {
        case .waiting: return (job.kind == .restore ? "Waiting for the tape" : "Waiting for the tapes", Theme.warn)
        case .preparing: return ("Preparing the tape\(job.tapes.count > 1 ? "s" : "")", Theme.lto)
        case .writing: return (with(job.kind == .duplicate ? "Writing both" : "Writing"), Theme.lto)
        case .indexing: return ("Writing the LTFS index", Theme.lto)
        case .readingBack: return (with("Verifying"), Theme.ok)
        case .unmounting: return ("Unmounting · LTFS writes its index", Theme.warn)
        case .restoring: return (with("Restoring"), Theme.ok)
        case .ejecting: return ("Ejecting", Theme.warn)
        case .sealed(let d): return (job.kind == .duplicate ? "Sealed on both" : "Sealed \(Self.hm.string(from: d))", Theme.ok)
        case .partial(let w): return (w, Theme.warn)
        case .failed: return ("Not sealed", Theme.error)
        case .stopped: return ("Cancelled", Theme.t3)
        }
    }
    static let hm: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

    func lane(item: TapeSession.Unit, tapeIndex t: Int, name: String) -> LaneRow {
        let p = job.progress[t]
        let bytes = max(item.bytes, 1)
        let written = p.writtenBytes(of: item.name), verified = p.verifiedBytes(of: item.name)
        let current = p.current == item.name && job.phase.isActive
        let sealed = job.sealed[t].contains(item.name)
        let failed = job.failed[t][item.name]
        let reading = p.isReadingBack(item.name)
        var state = "QUEUED", color = Theme.t3
        if sealed { state = "SEALED"; color = Theme.ok }
        else if failed != nil || (!job.phase.isActive && job.finished != nil) { state = "FAILED"; color = Theme.error }
        else if current { state = reading ? "READ-BACK" : "WRITE"; color = reading ? Theme.ok : Theme.lto }
        else if written >= item.bytes && item.bytes > 0 { state = "WRITTEN"; color = Theme.t2 }
        let fraction = sealed ? 1 : reading || verified > 0 ? Double(verified) / Double(bytes) : Double(written) / Double(bytes)
        let shown = reading || sealed ? verified : written
        return LaneRow(swatch: current || sealed ? Theme.lto : Theme.rgb(0x555555), name: name,
                       fraction: fraction, color: failed != nil ? Theme.error : reading || sealed ? Theme.ok : Theme.lto,
                       rate: current ? p.rate : nil,
                       amount: written == 0 && !sealed ? ByteCount.format(item.bytes) : "\(tb(shown)) / \(ByteCount.format(item.bytes))",
                       state: state, stateColor: color, striped: reading)
    }

    func tb(_ n: UInt64) -> String {
        n >= 1_000_000_000_000 ? String(format: "%.2f", Double(n) / 1e12) : n >= 1_000_000_000 ? String(format: "%.1f GB", Double(n) / 1e9) : ByteCount.format(n)
    }

    @ViewBuilder var write: some View {
        if case .waiting(let w) = job.phase { WaitBanner(text: w, job: job) }
        else if !job.phase.isActive { seal(job.tapes.indices.map { _ in true }) }
        ForEach(job.items) { u in lane(item: u, tapeIndex: 0, name: u.name) }
        more
    }

    @ViewBuilder var duplicate: some View {
        if case .waiting(let w) = job.phase { WaitBanner(text: w, job: job) }
        else if !job.phase.isActive { seal(job.tapes.indices.map { _ in true }) }
        ForEach(job.items) { u in
            let both = job.sealed.allSatisfy { $0.contains(u.name) }
            HStack {
                Text(u.name).font(Theme.ui(11.5, .semibold)).foregroundStyle(Theme.t1)
                Text(ByteCount.format(u.bytes)).font(Theme.mono(10.5)).foregroundStyle(Theme.t3)
                Spacer()
                if both { PhaseText(text: "Sealed on both", color: Theme.ok) }
            }
            .padding(.top, 2)
            ForEach(job.tapes.indices, id: \.self) { i in lane(item: u, tapeIndex: i, name: "Drive \(job.drives[i]) · \(job.tapes[i])") }
        }
        more
    }

    @ViewBuilder var restore: some View {
        if case .waiting = job.phase {
            WaitBanner(text: "Insert \(job.tapes[0])", detail: "in a free drive. The restore starts by itself once the tape is read; the tape is ejected after.", job: job)
        } else if !job.phase.isActive {
            SealLine(ok: job.phase == .sealed(job.finished ?? Date()) || { if case .sealed = job.phase { return true }; return false }(),
                     text: job.summary ?? TapeModel.phaseWords(job.phase), buttons: [])
        } else {
            let p = job.progress[0]
            LaneRow(swatch: Theme.lto, name: "\(job.restoreFiles.count) files", fraction: p.fraction, color: Theme.ok, rate: p.rate,
                    amount: "\(tb(p.bytesWritten)) / \(ByteCount.format(p.plannedBytes))", state: job.phase == .ejecting ? "EJECT" : "RESTORE", stateColor: Theme.ok)
        }
    }

    @ViewBuilder var more: some View {
        if job.phase.isActive && !job.phase.isWaiting || job.progress.first?.history.isEmpty == false {
            HStack(spacing: 16) {
                Text(moreText).lineLimit(1).truncationMode(.middle)
                Spacer()
                if job.progress.first?.history.isEmpty == false || job.phase.isActive {
                    Button(job.showChart ? "Hide speed chart ▾" : "Show speed chart ▸") { job.showChart.toggle() }
                        .buttonStyle(.plain).foregroundStyle(Theme.t2)
                }
            }
            .font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
            if job.showChart, let p = job.progress.first { SessionChart(s: p, live: job.phase.isActive) }
        }
    }

    var moreText: String {
        switch job.phase {
        case .writing, .readingBack:
            let verb = job.phase == .readingBack ? "Reading back" : "Writing"
            return "\(verb) \(job.currentFile ?? "…")\(job.filesTotal > 0 ? " · \(job.filesDone) of \(job.filesTotal) files" : "")"
        case .indexing: return "Everything written: LTFS writes the tape's index, then the tape is read back"
        case .unmounting: return "Sealed items are in the catalogue · LTFS writes its last index (up to a few minutes)"
        case .preparing: return "Identifying the tape\(job.tapes.count > 1 ? "s" : ""), checking the room\(job.isNew.contains(true) ? ", formatting the new tape" : ""), mounting"
        default:
            if job.kind == .duplicate { return "A film counts as archived once it is sealed on both tapes" }
            if let s = job.writeStarted, let r = job.readBackStarted { return "Written in \(Self.duration(r.timeIntervalSince(s))) · read back in \(Self.duration((job.finished ?? Date()).timeIntervalSince(r)))" }
            return ""
        }
    }

    static func duration(_ s: TimeInterval) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? "\(t / 3600) h \(String(format: "%02d", t / 60 % 60))" : t >= 60 ? "\(t / 60) min \(t % 60) s" : "\(t) s"
    }

    func seal(_: [Bool]) -> some View {
        let all = job.sealedEverywhere
        let files = job.sealed.indices.map { i in job.progress[i].items.filter { job.sealed[i].contains($0.name) }.count }
        let ok = all.count == job.items.count
        let text: String
        if job.kind == .duplicate {
            text = ok ? "\(job.tapes.joined(separator: " and ")) · \(all.count) film\(all.count == 1 ? "" : "s") read back on each"
                      : "\(all.count) of \(job.items.count) films sealed on both tapes" + failures
        } else {
            text = ok ? "\(all.count) film\(all.count == 1 ? "" : "s") read back and matched · catalogue updated"
                      : "\(all.count) of \(job.items.count) films sealed" + failures
        }
        _ = files
        return SealLine(ok: ok, text: text, buttons: [(job.tapes.count > 1 ? "Labels" : "Label", { for t in job.tapes { tape.printLabel(t) } })])
    }

    var failures: String {
        let f = job.failed.enumerated().flatMap { i, d in d.map { "\($0.key) on \(job.tapes[i]): \($0.value)" } }
        if case .failed(let why) = job.phase, f.isEmpty { return " · \(why)" }
        return f.first.map { " · \($0)" } ?? ""
    }
}

struct SealLine: View {
    let ok: Bool
    let text: String
    let buttons: [(String, () -> Void)]
    var body: some View {
        let tint = ok ? Theme.ok : Theme.error
        HStack(spacing: 10) {
            Text(ok ? "VERIFIED" : "NOT SEALED").font(Theme.ui(11, .semibold)).tracking(0.4).foregroundStyle(tint)
            Text(text).font(Theme.ui(11)).foregroundStyle(Theme.t2).lineLimit(2)
            Spacer()
            ForEach(Array(buttons.enumerated()), id: \.offset) { _, b in
                Button(b.0, action: b.1).buttonStyle(ConsoleButtonStyle(small: true))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(0.07)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(0.22))))
    }
}

/// « Waiting for the tape »: what to insert where (Cockpit shows the same message).
struct WaitBanner: View {
    @EnvironmentObject var tape: TapeModel
    let text: String
    var detail: String? = nil
    @ObservedObject var job: TapeJob
    var body: some View {
        HStack(spacing: 10) {
            Text(text).font(Theme.ui(11.5, .semibold)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            if let detail { Text(detail).font(Theme.ui(11.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true) }
            Spacer()
            Button("Cancel") { tape.stop(job) }.buttonStyle(ConsoleButtonStyle(small: true))
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.warn.opacity(0.07)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.warn.opacity(0.25))))
    }
}

// MARK: - Right: drives and catalogue

struct DrivesPane: View {
    @EnvironmentObject var tape: TapeModel
    @State var tab: Int
    @State private var formatting: String?

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(tabs: ["Drives", "Catalogue"], selected: $tab,
                       note: tab == 0 ? (tape.isSimulated ? "simulated · \(tape.driveStates.count) drives" : "\(tape.driveStates.count) × LTO-\(tape.settings.generation)")
                                      : tape.catalogueStatus ?? "\(tape.tapes.count) in catalogue")
            if tab == 0 { drives } else { CatalogueList() }
        }
        .background(Theme.b2)
        .sheet(item: Binding(get: { formatting.map(SheetDrive.init) }, set: { formatting = $0?.id })) { d in
            FormatTapeSheet(drive: d.id).environmentObject(tape)
        }
    }

    struct SheetDrive: Identifiable { let id: String }

    var drives: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(tape.orderedDrives) { d in
                        SectionLabel(title: "Drive \(d.id)", note: [d.model, d.serial.isEmpty ? "" : "S/N \(d.serial)"].filter { !$0.isEmpty }.joined(separator: " · "))
                        DriveCardView(d: d, format: { formatting = d.id })
                    }
                    if tape.driveStates.isEmpty {
                        Text(tape.isSimulated ? "The simulated library has no drive." : "No drive listed yet. Check the drives: LTFS lists them (never while another program holds one).")
                            .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14).fixedSize(horizontal: false, vertical: true)
                    }
                    if let why = tape.checkBlocked ?? tape.drivesNotListed {
                        Text(why).font(Theme.ui(10.5)).foregroundStyle(Theme.warn)
                            .padding(.horizontal, 14).padding(.vertical, 4).fixedSize(horizontal: false, vertical: true)
                    }
                    NextTapes()
                    let problems = tape.preflight.filter { $0.state != .ok }
                    if !problems.isEmpty {
                        SectionLabel(title: "Preflight", note: "Preferences › Tape for more")
                        ForEach(problems, id: \.title) { c in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: c.state == .warning ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                                    .foregroundStyle(c.state == .warning ? Theme.warn : Theme.error)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(c.title).font(Theme.ui(11.5, .semibold))
                                    Text(c.detail).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 3)
                        }
                    }
                }
            }
            HStack(spacing: 6) {
                Button(tape.driveStates.count == 2 ? "Check both drives" : "Check the drives") { tape.checkAllDrives() }
                    .frame(maxWidth: .infinity)
                    .disabled(tape.driveStates.values.contains { $0.activity == .checking } || tape.checkBlocked != nil)
                    .help(tape.checkBlocked ?? "List the drives, and look at what each idle drive holds (never loads a cartridge)")
                let blank = tape.orderedDrives.first { $0.isIdle && $0.mount == nil && $0.holds == .blank }
                Button("Format a tape…") { formatting = blank?.id }
                    .frame(maxWidth: .infinity)
                    .disabled(blank == nil)
                    .help(blank == nil ? "Insert a blank tape in a free drive, then check the drives" : "Format the blank tape in drive \(blank!.id)")
            }
            .buttonStyle(ConsoleButtonStyle()).padding(10)
        }
    }
}

/// One drive: the tape, its space (what the plan adds), its state, and the drive's buttons.
struct DriveCardView: View {
    @EnvironmentObject var tape: TapeModel
    let d: DriveInfo
    var format: () -> Void

    var body: some View {
        let c = tape.card(d)
        let known = c.tape.flatMap { t in tape.tapes.first { $0.name == t } }
        let selected = tape.writeMode == .single && tape.settings.drive == d.id
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 3).fill(c.tape != nil || d.holds == .blank ? Theme.lto : Theme.rgb(0x3A3A3A)).frame(width: 10, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    if let t = c.tape { Text(t).font(Theme.mono(15, .semibold)).lineLimit(1) }
                    else {
                        Text(c.kind == .waitingForTape ? "Waiting for a tape" : d.holds == .blank ? "Blank tape" : d.holds == .empty ? "No tape" : "Drive \(d.id)")
                            .font(Theme.ui(13, .medium)).foregroundStyle(Theme.t3).lineLimit(1)
                    }
                    Caps(origin(known), size: 9.5)
                }
                Spacer(minLength: 4)
                if let p = c.pill { Pill(text: p, style: pillStyle(c)) }
            }
            capacity(c, known)
            if let r = tape.readStatus[d.id] {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.mini)
                    Text("Reading into the catalogue · \(r)").font(Theme.ui(10.5)).foregroundStyle(Theme.ok).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Stop") { tape.stopReading(d.id) }.buttonStyle(ConsoleButtonStyle(small: true))
                }
            } else if known == nil, d.tape != nil, canRead(c) {
                // A tape nobody catalogued here (written elsewhere, Canister's, before AlphaReplica):
                // its contents read, it can be restored like any other.
                HStack(spacing: 7) {
                    Text("To restore from it, read it first").font(Theme.ui(10.5)).foregroundStyle(Theme.warn)
                    Spacer(minLength: 4)
                    Button("Read its contents") { tape.readContents(d.id) }.buttonStyle(ConsoleButtonStyle(small: true))
                        .help("Its file list from the tape's LTFS index and the hashes of its own hash lists (minutes), read-only, so it can be restored")
                }
            }
            HStack(spacing: 7) {
                Circle().fill(dotColor(c.dot)).frame(width: 7, height: 7).shadow(color: c.dot == .ok || c.dot == .writing ? dotColor(c.dot).opacity(0.7) : .clear, radius: 3)
                Text(c.state).font(Theme.ui(11)).foregroundStyle(Theme.t2).lineLimit(2).help(c.state)
                Spacer(minLength: 4)
                Text(stateNote(c)).font(Theme.mono(10)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.head)
            }
            buttons(c)
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .raised()
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(c.kind == .writing || c.kind == .verifying ? Theme.lto.opacity(0.6) : selected ? Theme.accent.opacity(0.7) : .clear, lineWidth: 1.5))
        .padding(.horizontal, 10).padding(.bottom, 10)
        .contentShape(Rectangle())
        .onTapGesture { tape.selectDrive(d.id) }
        .help(tape.writeMode == .single ? "Click: One drive writes with this drive" : "")
    }

    func origin(_ known: TapeCatalog.Tape?) -> String {
        guard let k = known else { return d.tape != nil ? "not in the catalogue" : "drive \(d.id)" }
        let f = DateFormatter(); f.dateFormat = "d MMM"
        let when = k.formatted.map { "formatted \(f.string(from: $0))" } ?? "\(Calendar.current.component(.year, from: k.updated))"
        if k.origin == "cockpit" { return "Cockpit's catalogue\(k.location.isEmpty ? "" : " · \(k.location)")" }
        return "\(TapeOrigin.label(k.origin)) · \(when)\(k.location.isEmpty ? "" : " · \(k.location)")"
    }

    func pillStyle(_ c: DriveCard) -> Pill.Style {
        switch c.kind {
        case .writing: return .warn
        case .verifying, .mountedReadOnly: return .ok
        case .waitingForTape, .held, .unmounting: return .warn
        default: return .neutral
        }
    }

    func dotColor(_ d: DriveCard.Dot) -> Color {
        switch d {
        case .off: return Theme.t3
        case .idle: return Theme.rgb(0x888888)
        case .ok: return Theme.ok
        case .writing: return Theme.lto
        case .wait: return Theme.warn
        case .error: return Theme.error
        }
    }

    func stateNote(_ c: DriveCard) -> String {
        switch c.kind {
        case .writing, .verifying:
            if let j = tape.job(on: d.id), let i = j.drives.firstIndex(of: d.id), let r = j.progress[i].rate { return "\(Int((r / 1e6).rounded())) MB/s" }
            return ""
        case .mountedReadOnly:
            if case .readOnly(let u)? = d.mount { return u.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
            return ""
        default:
            return d.seen.map { "read \(TapeJobRow.hm.string(from: $0))" } ?? ""
        }
    }

    @ViewBuilder func capacity(_ c: DriveCard, _ known: TapeCatalog.Tape?) -> some View {
        let job = tape.job(on: d.id)
        let newTape = d.holds == .blank || (job != nil && known == nil)
        let total = Double(d.info?.total ?? known.map { $0.capacity > 0 ? $0.capacity : LTOGeneration.capacity[$0.generation ?? tape.settings.generation] ?? 0 }
                           ?? (newTape ? LTOGeneration.capacity[tape.settings.generation] ?? 0 : 0))
        let free = Double(d.info?.free ?? (known.map { UInt64(max(0, Double($0.capacity > 0 ? $0.capacity : 0) - Double($0.used))) } ?? UInt64(total)))
        let jobIndex = job.flatMap { $0.drives.firstIndex(of: d.id) }
        let planned = Double(job?.bytes ?? tape.writePlan.sessions.first { $0.drives.contains(d.id) }?.bytes ?? 0)
        let p = jobIndex.map { job!.progress[$0] }
        if total > 0 {
            TapeSpaceBar(capacity: total, already: max(0, total - free), planned: planned,
                         written: p.map { Double($0.bytesWritten) }, verified: p.map { Double($0.bytesVerified) }, dim: job == nil, height: 4)
            HStack {
                Text("\(ByteCount.format(UInt64(free))) free of \(ByteCount.format(UInt64(total)))")
                Spacer()
                if c.finder.enabled {
                    Button("Show in Finder") { tape.showInFinder(d.id) }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                } else if let p {
                    Text("\(Int(p.fraction * 100)) %")
                } else if planned > 0 {
                    Text("+\(ByteCount.format(UInt64(planned))) planned")
                } else if let k = known {
                    Text("\(k.fileCount) file\(k.fileCount == 1 ? "" : "s")")
                }
            }
            .font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
        } else {
            Rectangle().fill(Theme.rgb(0x111111)).frame(height: 4).clipShape(RoundedRectangle(cornerRadius: 2))
            Text(c.kind == .free ? "insert a tape" : c.kind == .held ? "not opened" : " ").font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
        }
    }

    func buttons(_ c: DriveCard) -> some View {
        HStack(spacing: 6) {
            if c.unmount.enabled || c.kind == .mountedReadOnly {
                cardButton("Unmount", c.unmount) { tape.unmountDrive(d.id) }
            } else if c.kind == .writing || c.kind == .verifying || c.kind == .unmounting {
                cardButton("Unmount", c.unmount) {}
            } else if c.kind == .ejected {
                // The only action that loads a cartridge from the drive's mouth.
                cardButton("Reload", c.reload, highlight: true) { tape.reload(d.id) }
            } else {
                cardButton("Mount", c.mount, highlight: c.mount.enabled) { tape.mountReadOnly(d.id) }
            }
            cardButton("Eject", c.eject) { tape.eject(d.id) }
            switch c.third {
            case .label: cardButton("Label", c.label) { if let t = c.tape { tape.printLabel(t) } }
            case .stop: cardButton("Stop", .init(enabled: true, reason: nil)) { if let j = tape.job(on: d.id) { tape.stop(j) } }
            case .cancel: cardButton("Cancel", .init(enabled: true, reason: nil)) { if let j = tape.job(on: d.id) { tape.stop(j) } }
            }
            Menu {
                Button("Check the drive") { tape.checkDrives([d.id]) }.disabled(!c.check.enabled)
                if c.finder.enabled { Button("Show in Finder") { tape.showInFinder(d.id) } }
                Divider()
                Button("Read its contents") { tape.readContents(d.id) }.disabled(!canRead(c))
                Button("Read its contents and every file (hours)") { tape.readContents(d.id, hash: true) }.disabled(!canRead(c))
                Divider()
                Button("Format…") { format() }.disabled(!c.format.enabled)
                Button("Erase…") { format() }.disabled(!c.erase.enabled)
                if tape.isSimulated, d.isIdle, d.mount == nil {
                    Divider()
                    Menu("Load (simulated library)") {
                        Button("A blank tape") { tape.loadSimulated(nil, in: d.id) }
                        ForEach(tape.tapes.filter { $0.origin == "replica" }, id: \.name) { t in Button(t.name) { tape.loadSimulated(t.name, in: d.id) } }
                    }
                    Button("Empty the drive (by hand)") { tape.emptySimulated(d.id) }
                    if case .ejected = d.holds { Button("Push the ejected tape back in (by hand)") { tape.pushInSimulated(d.id) } }
                }
            } label: { Text("⋯") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .frame(width: 30, height: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.rgb(0x2E2E2E)).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.black.opacity(0.8))))
                .help("Check the drive, Read its contents, Format…, Erase…")
        }
    }

    /// Read its contents: a named tape, idle, not mounted or mounted read-only by this AlphaReplica.
    func canRead(_ c: DriveCard) -> Bool {
        d.tape != nil && d.activity == nil && tape.readStatus[d.id] == nil && (c.mount.enabled || (c.kind == .mountedReadOnly && c.unmount.enabled))
    }

    func cardButton(_ title: String, _ a: DriveCard.Action, highlight: Bool = false, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(title).font(.system(size: 11)).frame(maxWidth: .infinity).frame(height: 24)
                .foregroundStyle(highlight ? Theme.rgb(0xFFD2A8) : Theme.t1)
                .background(RoundedRectangle(cornerRadius: 5)
                    .fill(highlight ? AnyShapeStyle(Theme.lto.opacity(0.22)) : AnyShapeStyle(LinearGradient(colors: [Theme.rgb(0x333333), Theme.rgb(0x2A2A2A)], startPoint: .top, endPoint: .bottom)))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.black.opacity(0.8))))
                .opacity(a.enabled ? 1 : 0.4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!a.enabled)
        .help(a.reason ?? title)
    }
}

/// NEXT: tapes to insert after the sessions running now (a restore's, the plan's new ones).
struct NextTapes: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        let restores = tape.waitingJobs.filter { $0.kind == .restore }
        let planned = tape.writePlan.sessions.flatMap { s in s.tapes.indices.compactMap { i -> (String, String, Bool)? in
            s.missing.isEmpty ? nil : (s.tapes[i], "drive \(s.drives[min(i, s.drives.count - 1)])", s.isNew[i]) } }
        let waiting = tape.waitingJobs.filter { $0.kind != .restore }.flatMap { j in j.tapes.indices.map { (j.tapes[$0], "drive \(j.drives[$0])", j.isNew[$0]) } }
        if !restores.isEmpty || !planned.isEmpty || !waiting.isEmpty {
            SectionLabel(title: "Next", note: "after this session")
            ForEach(restores) { j in nextCard(j.tapes[0], "for the restore\(j.requestedBy.map { " asked by \($0)" } ?? "") · read only", "Insert", .warn) }
            ForEach(Array((waiting + planned).enumerated()), id: \.offset) { _, x in
                nextCard(x.0, x.2 ? "blank · formatted when inserted in \(x.1)" : "in \(x.1)", x.2 ? "New" : "Insert", x.2 ? .neutral : .warn)
            }
        }
    }

    func nextCard(_ name: String, _ sub: String, _ pill: String, _ style: Pill.Style) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3).fill(Theme.rgb(0x5A5A5A)).frame(width: 10, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(Theme.mono(12, .semibold))
                Text(sub).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(1)
            }
            Spacer()
            Pill(text: pill, style: style)
        }
        .padding(.horizontal, 11).padding(.vertical, 9).raised()
        .padding(.horizontal, 10).padding(.bottom, 8)
    }
}

/// CATALOGUE: every tape AlphaReplica knows (moved from the left in 0.3), and the export.
struct CatalogueList: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        VStack(spacing: 0) {
            CatalogueNotice()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(tape.tapes, id: \.name) { t in TapeRow(t: t, loaded: tape.driveStates.values.contains { $0.tape == t.name }) }
                    if tape.tapes.isEmpty {
                        Text("No tape yet. Tapes appear here once written or formatted.")
                            .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Text(tape.lastExport.map { "Exported \(TapeJobRow.hm.string(from: $0))" } ?? (tape.cockpit != nil ? "Export for Cockpit" : "Catalogue export")).font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
                Spacer()
                Button("Export") { tape.export() }.help("Write tapes.json and tapes/<TAPE>.jsonl, the open catalogue other tools read (docs/bridge.md § 1)")
            }
            .buttonStyle(ConsoleButtonStyle(small: true)).padding(10)
            .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        }
    }
}

struct TapeRow: View {
    @EnvironmentObject var tape: TapeModel
    let t: TapeCatalog.Tape
    let loaded: Bool
    var body: some View {
        let cap = t.capacity > 0 ? t.capacity : (t.generation.flatMap { LTOGeneration.capacity[$0] } ?? 0)
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2).fill(loaded ? Theme.lto : Theme.rgb(0x5A5A5A)).frame(width: 8, height: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(t.name).font(Theme.mono(11.5, .semibold)).lineLimit(1)
                    Spacer()
                    if loaded { Pill(text: "In drive", style: .warn) }
                    Pill(text: TapeOrigin.label(t.origin), style: t.origin == "replica" ? .accent : .neutral)
                }
                if cap > 0 { Bar(fraction: Double(t.used) / Double(cap), color: loaded ? Theme.lto : Theme.rgb(0x5A5A5A)) }
                Text("\(t.fileCount) file\(t.fileCount == 1 ? "" : "s") · \(ByteCount.format(t.used))\(cap > 0 ? " of \(ByteCount.format(cap))" : "")\(t.location.isEmpty ? "" : " · \(t.location)")")
                    .font(Theme.mono(10)).foregroundStyle(Theme.t3)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .contentShape(Rectangle())
        .onTapGesture { tape.openTape(t.name) }
        .help("Click to see its folders in Find & restore")
        .contextMenu {
            Button("Print label…") { tape.printLabel(t.name) }
            Button("Open in Find & restore") { tape.openTape(t.name) }
        }
    }
}

/// A tape's space: what is already on it (grey), what this session puts on it — first as a
/// preview (pale), then written (orange) and read back (green) as the session goes.
struct TapeSpaceBar: View {
    let capacity: Double
    let already: Double
    let planned: Double
    var written: Double?
    var verified: Double?
    var dim = false
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, cap = max(capacity, 1)
            let x0 = w * min(1, already / cap)
            let plannedW = planned > 0 ? max(4, w * min(1, planned / cap)) : 0
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.rgb(0x111111))
                Rectangle().fill(Theme.rgb(0x5A5A5A)).frame(width: x0)
                Rectangle().fill(Theme.lto.opacity(written == nil ? (dim ? 0.4 : 1) : 0.28)).frame(width: plannedW).offset(x: x0)
                if let written {
                    Rectangle().fill(Theme.lto).frame(width: plannedW * min(1, written / max(planned, 1))).offset(x: x0)
                }
                if let verified, verified > 0 {
                    Rectangle().fill(Theme.ok).frame(width: plannedW * min(1, verified / max(planned, 1))).offset(x: x0)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .frame(height: height)
        .help(written == nil
              ? (already > 0 ? "Grey: already on the tape. Orange: planned." : "Planned")
              : "Grey: already on the tape. Pale: still to write. Orange: written. Green: read back and verified.")
    }
}

/// Format a blank tape, or erase an LTFS one: the same few choices as Canister's "Erase LTO Tape".
struct FormatTapeSheet: View {
    @EnvironmentObject var tape: TapeModel
    /// The drive whose tape is formatted (the selected one by default).
    var drive: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var serial = ""
    /// The operator typed a serial: it no longer follows the name.
    @State private var serialEdited = false
    @State private var discovery = true
    @State private var netflix = false
    @State private var confirm = ""
    @State private var running = false
    @State private var failure: String?

    /// The LTFS volume this would destroy (nil: a blank tape).
    var driveID: String { drive ?? tape.settings.drive }
    var info: DriveInfo? { tape.driveStates[driveID] }
    var erasing: String? { info?.tape }
    var tapeInDrive: Bool { info.map { $0.holds == .blank || $0.tape != nil } ?? false }
    var format: TapeFormat {
        TapeFormat(name: name.trimmingCharacters(in: .whitespaces), serial: serial, discovery: discovery, netflix: netflix, erase: erasing != nil)
    }
    var ready: Bool { !running && tapeInDrive && format.problems.isEmpty && (erasing == nil || confirm == erasing) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(erasing.map { "Erase \($0)?" } ?? "Format the tape in drive \(driveID)").font(Theme.ui(15, .semibold))
            Text(erasing == nil ? "The tape in drive \(driveID) reads as blank or not LTFS: formatting destroys whatever is on it and makes it an LTFS tape with this name."
                                : "Everything on this tape is deleted. This cannot be undone.")
                .font(Theme.ui(11.5)).foregroundStyle(erasing == nil ? Theme.t2 : Theme.warn).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Name", text: $name, prompt: Text("Tape name"))
                    .onChange(of: name) { _, new in if !serialEdited { serial = TapeFormat.serial(forName: new) } }
                // From the name unless typed: two tapes formatted the same day get different serials.
                TextField("Serial", text: Binding(get: { serial }, set: { new in
                    serial = String(new.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(6))
                    serialEdited = true
                }))
                Toggle("Discovery Channel compatibility", isOn: $discovery)
                Toggle("Netflix compatibility (no hardware compression)", isOn: $netflix)
                if let e = erasing { TextField("Confirm", text: $confirm, prompt: Text("Type \(e)")) }
            }
            .formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true).disabled(running)
            if running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Formatting takes a minute or two. Leave the tape in the drive.").font(Theme.ui(11)).foregroundStyle(Theme.t2)
                }
            } else if let failure {
                Text(failure).font(Theme.ui(11)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else if !name.isEmpty, let why = format.problems.first {
                Text(why).font(Theme.ui(11)).foregroundStyle(Theme.warn)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(running)
                Button(erasing == nil ? "Format" : "Erase") {
                    running = true; failure = nil
                    tape.format(format, confirmed: erasing, drive: driveID) { e in
                        running = false
                        if let e { failure = "\(e)" } else { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction).disabled(!ready)
            }
        }
        .padding(20).frame(width: 440)
    }
}

struct FirmwareUpdateSheet: View {
    @EnvironmentObject var tape: TapeModel
    @Environment(\.dismiss) private var dismiss
    let drive: TapeHardware
    @State private var file: URL?
    @State private var fileSHA256: String?
    @State private var confirm = ""
    /// What ITDT lists, and the drive picked from it: the firmware goes there and nowhere else.
    @State private var scanned: [ITDTTool.Device] = []
    @State private var target: ITDTTool.Device?
    @State private var scanning = false
    @State private var running = false
    @State private var output: [String] = []
    @State private var result: Bool?

    var refusals: [ITDTTool.Refusal] {
        ITDTTool.preflight(drive: drive, file: file, confirmation: confirm, tool: ITDTTool.locate(),
                           target: target, scanned: scanned, fileSHA256: fileSHA256, catalog: tape.firmware)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Update the firmware of \(drive.vendor) \(drive.model)").font(Theme.ui(15, .semibold))
            Text("Current firmware \(drive.firmware). A firmware update takes several minutes. Do not unplug, power off or use the drive until it reports PASSED; afterwards, power-cycle the drive.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
            Text("ITDT used: \(ITDTTool.locate()?.path ?? "not installed")").font(Theme.mono(10.5)).foregroundStyle(Theme.t3).textSelection(.enabled)
            if tape.hardware.count > 1 {
                Text("\(tape.hardware.count) drives are connected. List them with ITDT and pick the one to update by its serial number (on the drive's label); only that drive is updated.")
                    .font(Theme.ui(11)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
            Form {
                HStack {
                    Text(file?.lastPathComponent ?? "No firmware file chosen").foregroundStyle(file == nil ? Theme.t3 : Theme.t1)
                    Spacer()
                    Button("Choose…") {
                        let p = NSOpenPanel(); p.allowedContentTypes = []; p.allowsOtherFileTypes = true
                        p.directoryURL = ITDTTool.locate()?.deletingLastPathComponent().appendingPathComponent("input")
                        if p.runModal() == .OK {
                            file = p.url
                            fileSHA256 = p.url.flatMap { try? MacFUSEInstaller.sha256(of: $0) }
                        }
                    }
                }
                if let h = fileSHA256 {
                    Text("SHA-256 \(h)").font(Theme.mono(10)).foregroundStyle(Theme.t3).textSelection(.enabled)
                        .help("Compare with the checksum on the vendor's download page.")
                }
                HStack {
                    Picker("Drive", selection: $target) {
                        Text(scanned.isEmpty ? "List the drives first" : "Choose a drive").tag(ITDTTool.Device?.none)
                        ForEach(scanned) { d in Text("\(d.name) · \(d.model) · \(d.firmware) · S/N \(d.serial)").tag(ITDTTool.Device?.some(d)) }
                    }
                    Button(scanning ? "Listing…" : "List drives") {
                        guard let tool = ITDTTool.locate() else { return }
                        // ITDT opens every drive to list them: they are taken for it, as for an update.
                        let taken: [String]
                        do { taken = try tape.beginFirmwareUpdate() } catch { output.append("✗ \(error)"); return }
                        scanning = true; target = nil; confirm = ""
                        Task.detached(priority: .userInitiated) {
                            let found = ITDTTool.scan(tool: tool)
                            await MainActor.run { scanned = found; scanning = false; tape.endFirmwareUpdate(taken) }
                        }
                    }
                    // ITDT opens every drive to list it: never while LTFS or Canister holds one.
                    .disabled(scanning || running || ITDTTool.locate() == nil || !ITDTTool.busy().isEmpty)
                }
                TextField("Type the chosen drive's serial number to confirm", text: $confirm)
            }
            .formStyle(.grouped)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(refusals.enumerated()), id: \.offset) { _, r in
                    Label(r.description, systemImage: "xmark.octagon.fill").font(Theme.ui(11)).foregroundStyle(Theme.error)
                }
                if refusals.isEmpty { Label("Ready", systemImage: "checkmark.circle.fill").font(Theme.ui(11)).foregroundStyle(Theme.ok) }
            }
            if !output.isEmpty {
                ScrollView { Text(output.suffix(200).joined(separator: "\n")).font(Theme.mono(10.5)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    .frame(height: 140).padding(6).background(Theme.rgb(0x161616))
            }
            if let result {
                Text(result ? "PASSED. Power-cycle the drive, then press Check again." : "FAILED. Read the output above; leave the drive powered until it is idle.")
                    .font(Theme.ui(12, .semibold)).foregroundStyle(result ? Theme.ok : Theme.error)
            }
            HStack {
                Spacer()
                Button(result == nil ? "Cancel" : "Close") { dismiss() }.disabled(running)
                Button(running ? "Updating…" : "Update firmware") {
                    guard let f = file, let tool = ITDTTool.locate(), let dev = target?.name else { return }
                    // Every drive is taken for the update: nothing of AlphaReplica opens one meanwhile.
                    let taken: [String]
                    do { taken = try tape.beginFirmwareUpdate() } catch { output.append("✗ \(error)"); return }
                    running = true
                    Task.detached(priority: .userInitiated) {
                        let r = ITDTTool.updateFirmware(tool: tool, device: dev, file: f) { line in
                            DispatchQueue.main.async { output.append(line) }
                        }
                        await MainActor.run { running = false; result = r.passed; tape.endFirmwareUpdate(taken); tape.refreshMaintenance() }
                    }
                }
                .buttonStyle(ConsoleButtonStyle(primary: true)).disabled(!refusals.isEmpty || running || result != nil)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

// MARK: - Top bar and status bar (TAPE)

/// « 2 DRIVES » « LTFS » (or SIMULATED) beside the workspace tabs.
struct TapeChips: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        Chip(text: "\(tape.driveStates.count) DRIVE\(tape.driveStates.count == 1 ? "" : "S")")
        Chip(text: tape.isSimulated ? "SIMULATED" : "LTFS")
        Chip(text: tape.writeMode.title.uppercased(), accent: tape.writeMode != .single)
    }
}

/// One LED per drive, then the tapes the plan still needs.
struct TapeStatusStrip: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        let needed = tape.writePlan.sessions.filter { !$0.isReady }.flatMap(\.tapes).count + tape.waitingJobs.flatMap(\.tapes).count
        HStack(spacing: 10) {
            ForEach(tape.orderedDrives) { d in
                let c = tape.card(d)
                LED(label: "Drive \(d.id)", color: c.dot == .writing ? Theme.lto : c.dot == .ok ? Theme.ok : c.dot == .wait ? Theme.warn : c.dot == .error ? Theme.error : Theme.t3)
                    .help("Drive \(d.id): \(c.state)")
            }
            Rectangle().fill(Theme.rgb(0x2E2E2E)).frame(width: 1, height: 14)
            Text(needed == 0 ? "NO TAPE NEEDED" : "\(needed) TAPE\(needed == 1 ? "" : "S") NEEDED").font(.system(size: 10.5, weight: .semibold)).tracking(0.5)
                .foregroundStyle(needed > 0 ? Theme.warn : Theme.t3)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x141414)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2E2E2E))))
    }
}

struct TapeStartStop: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        if tape.jobs.contains(where: { $0.phase.isActive && $0.kind != .restore }) {
            Button("Stop") { tape.stop() }.buttonStyle(ConsoleButtonStyle())
                .help("Stop every session after the buffer in flight; what is sealed stays archived")
        }
        let n = tape.writePlan.sessions.count
        Button { tape.start() } label: {
            HStack(spacing: 6) {
                Image(systemName: "play.fill").font(.system(size: 9))
                Text(tape.writeMode == .duplicate ? "Start duplicate" : n <= 1 ? "Start" : "Start \(n) sessions")
            }
        }
        .buttonStyle(ConsoleButtonStyle(primary: true))
        .disabled(tape.startProblem != nil)
        .help(tape.startProblem ?? "Write, read back and seal")
        .keyboardShortcut(.return, modifiers: .command)
    }
}

struct TapeStatusBar: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        let busy = tape.orderedDrives.filter { !$0.isIdle || $0.mount != nil }.count
        let planned = tape.writePlan.sessions.reduce(UInt64(0)) { $0 + $1.bytes * UInt64($1.tapes.count) }
        HStack(spacing: 16) {
            Text("\(Text("\(tape.driveStates.count)").foregroundColor(Theme.t2)) drives · \(Text("\(busy)").foregroundColor(Theme.t2)) busy")
            if planned > 0 { Text("\(Text(ByteCount.format(planned)).foregroundColor(Theme.t2)) planned") }
            Text("Catalogue: \(Text("\(tape.tapes.count)").foregroundColor(Theme.t2)) tapes\(tape.lastExport.map { " · exported \(TapeJobRow.hm.string(from: $0))" } ?? "")")
            Spacer()
            Text("Tape settings and maintenance → Preferences › Tape")
        }
        .font(Theme.ui(10.5))
        .foregroundStyle(Theme.t3)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(Theme.rgb(0x171717))
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}


// MARK: - Same name

/// The same-name question over the TAPE workspace (not a window sheet: the top bar, OFFLOAD and
/// COPY stay usable, a comparison going on in the background). Closed only by an answer; the model
/// then asks the next clash, if any. Each question gets a view of its own (`.id`): a name typed
/// for one is never offered for the next.
struct SameNameOverlay: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        if let c = tape.sameName {
            ZStack {
                Color.black.opacity(0.55).contentShape(Rectangle()).onTapGesture {}
                SameNameSheet(clash: c).id(c.id)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Theme.b2))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.rgb(0x2E2E2E)))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .shadow(color: .black.opacity(0.5), radius: 18, y: 6)
            }
        }
    }
}

/// A folder dropped with the name (or the tape place) of an item already listed: Cancel, Rename (the
/// new folder gets another name on the tape; the folder itself is never renamed), or Merge (both
/// folders one item, one folder on the tape — offered for two folders dropped by hand only).
struct SameNameSheet: View {
    @EnvironmentObject var tape: TapeModel
    let clash: TapeSameName.Clash
    @State private var name = ""
    @State private var failure: String?

    var problem: String? { TapeSameName.renameProblem(name, folder: clash.folder, items: tape.units, tape.sameNameContext) }
    var comparing: Bool { if case .comparing = tape.mergeState { return true }; return false }
    var sameName: Bool { clash.name.precomposedStringWithCanonicalMapping.lowercased() == clash.existing.name.precomposedStringWithCanonicalMapping.lowercased() }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "square.on.square").font(.system(size: 18)).foregroundStyle(Theme.warn)
                Text(sameName ? "Two folders named “\(clash.name)”" : "“\(clash.name)” would land on another item's place")
                    .font(Theme.ui(15, .semibold)).lineLimit(2)
            }
            Text(sameName ? "On the tape an item is its name and its folder: these two cannot be told apart. Choose what to do with the folder just added."
                          : clash.why)
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                source(title: "Already listed", paths: clash.existing.sources, onTape: clash.existing.pathOnTape,
                       pill: clash.existingIsFromComposition ? ("Cockpit", .accent) : clash.existingIsInJob ? ("In a job", .warn) : clash.existing.isMerged ? ("Merged", .accent) : nil)
                source(title: "Just added", paths: [clash.folder], onTape: clash.name, pill: ("New", .neutral))
            }
            if clash.existingIsFromComposition {
                note("“\(clash.existing.name)” comes from Cockpit's composition and keeps its name. Rename the new folder, or cancel.")
            } else if clash.existingIsInJob {
                note("“\(clash.existing.name)” is in a job already. Rename the new folder, or cancel.")
            }

            // Rename
            VStack(alignment: .leading, spacing: 6) {
                Caps("Rename the new folder on the tape", size: 9.5, color: Theme.t2)
                HStack(spacing: 8) {
                    TextField("", text: $name, prompt: Text("Name on the tape"))
                        .textFieldStyle(.plain).font(Theme.mono(12)).padding(.horizontal, 8).frame(height: 26)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Theme.rgb(0x121212)).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(problem == nil ? Theme.rgb(0x2A2A2A) : Theme.warn.opacity(0.6))))
                        .onSubmit(rename)
                }
                Text(problem ?? "Free: written to tape:/\(name.trimmingCharacters(in: .whitespaces)). The folder on disk keeps its name.")
                    .font(Theme.ui(10.5)).foregroundStyle(problem == nil ? Theme.ok : Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
            .disabled(comparing)

            // Merge
            if clash.canMerge {
                VStack(alignment: .leading, spacing: 6) {
                    Caps("Or merge both into one item", size: 9.5, color: Theme.t2)
                    Text("Both folders are written as tape:/\(clash.existing.pathOnTape), never split across tapes. A file at the same place in both is kept once if it is the same file (size and xxh128, compared now, and each copy hashed again as it is written); any other is refused.")
                        .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                    switch tape.mergeState {
                    case .comparing(let p):
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                if p.toRead > 0 {
                                    ProgressView(value: Double(min(p.read, p.toRead)), total: Double(p.toRead)).progressViewStyle(.linear).frame(maxWidth: .infinity)
                                } else {
                                    ProgressView().controlSize(.small)
                                    Spacer(minLength: 0)
                                }
                                Button("Stop") { tape.stopMerge() }.buttonStyle(ConsoleButtonStyle(small: true))
                                    .help("Stop comparing; the question stays: Cancel, Rename, or Merge again")
                            }
                            Text(Self.progressLine(p)).font(Theme.ui(11)).foregroundStyle(Theme.t2).monospacedDigit()
                            Text("Runs in the background: OFFLOAD and COPY stay usable. Answering this question ends it.")
                                .font(Theme.ui(10)).foregroundStyle(Theme.t3)
                        }
                    case .refused(let why):
                        ScrollView {
                            Text(why).font(Theme.mono(10.5)).foregroundStyle(Theme.t1).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxHeight: 150)
                        .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(Theme.error.opacity(0.10)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.error.opacity(0.35))))
                    case nil: EmptyView()
                    }
                }
            }
            if let failure { Text(failure).font(Theme.ui(11)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true) }
            if tape.foldersWaiting > 0 {
                Text("\(tape.foldersWaiting) more folder\(tape.foldersWaiting == 1 ? "" : "s") dropped with it, added after this one.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { answer(.cancel) }.keyboardShortcut(.cancelAction).buttonStyle(ConsoleButtonStyle())
                    .help("The new folder is not added")
                if clash.canMerge {
                    let refused: Bool = { if case .refused = tape.mergeState { return true }; return false }()
                    Button("Merge") { failure = nil; tape.startMerge() }.buttonStyle(ConsoleButtonStyle())
                        .disabled(comparing || refused).help(refused ? "These folders cannot be merged: cancel or rename" : "Both folders become one item")
                }
                Button("Rename") { rename() }.keyboardShortcut(.defaultAction).buttonStyle(ConsoleButtonStyle(primary: true))
                    .disabled(problem != nil || comparing)
            }
        }
        .padding(20).frame(width: 540)
        .background(Theme.b2)
        .onAppear { if name.isEmpty { name = clash.suggestion } }
    }

    static func progressLine(_ p: TapeMerge.Progress) -> String {
        guard p.toRead > 0 else { return "Looking at the folders… \(p.entries) files and folders" }
        let pct = Int((Double(min(p.read, p.toRead)) / Double(p.toRead) * 100).rounded(.down))
        return "Comparing the files found in both… \(ByteCount.format(p.read)) of \(ByteCount.format(p.toRead)) read (\(pct) %)"
    }

    func rename() {
        guard problem == nil else { return }
        answer(.rename(name))
    }

    func answer(_ a: TapeSameName.Answer) {
        do { failure = nil; try tape.answerSameName(a) } catch { failure = "\(error)" }
    }

    func note(_ text: String) -> some View {
        Text(text).font(Theme.ui(11)).foregroundStyle(Theme.t1).fixedSize(horizontal: false, vertical: true)
            .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 6).fill(Theme.accent.opacity(0.10)))
    }

    func source(title: String, paths: [URL], onTape: String, pill: (String, Pill.Style)?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            TapeCardIcon(system: paths.count > 1 ? "square.stack" : "folder")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Caps(title, size: 9, color: Theme.t3)
                    if let pill { Pill(text: pill.0, style: pill.1) }
                }
                ForEach(paths, id: \.self) { p in
                    Text(p.path).font(Theme.mono(11)).foregroundStyle(Theme.t1).lineLimit(1).truncationMode(.middle).help(p.path).textSelection(.enabled)
                }
                Text("→ tape:/\(onTape)").font(Theme.mono(10.5)).foregroundStyle(Theme.t3)
            }
            Spacer(minLength: 0)
        }
        .padding(10).raised()
    }
}
