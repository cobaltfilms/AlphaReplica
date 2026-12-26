import SwiftUI
import UniformTypeIdentifiers
import ReplicaEngine
import ReplicaKit
import ReplicaHash
import ReplicaMedia
import ReplicaCloud

/// The three-pane copy screen. OFFLOAD (shoot cards) and COPY (drives and folders as they are)
/// share it; each shows its own sources and transfers, and the same destinations.
struct TransferWorkspace: View {
    @EnvironmentObject var model: OffloadModel
    let mode: SourceMode
    var body: some View {
        HStack(spacing: 1) {
            SourcesPane(mode: mode).frame(width: 300)
            TransfersPane(mode: mode, cockpit: model.cockpitCopies).frame(minWidth: 520, maxWidth: .infinity)
            DestinationsPane(mode: mode).frame(width: 330)
        }
        .background(Theme.line)
    }
}

// MARK: - Sources

struct SourcesPane: View {
    @EnvironmentObject var model: OffloadModel
    let mode: SourceMode
    @State private var tab = 0
    @State private var dropHover = false
    @State private var browsing = false

    var body: some View {
        let mine = model.sources(in: mode)
        VStack(spacing: 0) {
            PaneHeader(tabs: [mode == .offload ? "Cards" : "Sources"], selected: $tab, note: "\(mine.count) ready")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if mode == .offload {
                        let cameras = mine.filter { $0.info.media != .sound }
                        let sound = mine.filter { $0.info.media == .sound }
                        if !cameras.isEmpty { SectionLabel(title: "Camera", note: "\(cameras.count)"); ForEach(cameras) { SourceCard(source: $0) } }
                        if !sound.isEmpty { SectionLabel(title: "Sound", note: "\(sound.count)"); ForEach(sound) { SourceCard(source: $0) } }
                        if !model.unreadableCards.isEmpty {
                            SectionLabel(title: "Unreadable", note: "\(model.unreadableCards.count)")
                            ForEach(model.unreadableCards) { UnreadableCardRow(card: $0) }
                        }
                        if mine.isEmpty && model.unreadableCards.isEmpty {
                            hint("Insert a camera or sound card. It appears here, labelled and linked to your destinations.")
                        }
                    } else {
                        let watched = mine.filter { $0.ruleID != nil }
                        let manual = mine.filter { $0.ruleID == nil }
                        if !watched.isEmpty { SectionLabel(title: "Watched", note: "\(watched.count)"); ForEach(watched) { SourceCard(source: $0) } }
                        if !manual.isEmpty { SectionLabel(title: "Drives and folders", note: "\(manual.count)"); ForEach(manual) { SourceCard(source: $0) } }
                        if mine.isEmpty {
                            hint("Copied as they are, under their own name, verified and sealed. Pick a drive below or drop a folder.")
                        }
                        if !model.otherDrives.isEmpty {
                            SectionLabel(title: "Other drives", note: "\(model.otherDrives.count)")
                            ForEach(model.otherDrives) { v in OtherDriveRow(volume: v) }
                        }
                    }
                    Button { browsing = true } label: {
                        VStack(spacing: 2) {
                            Text("Browse drives…").font(Theme.ui(11.5, .medium))
                            Text(mode == .offload ? "or drop a card or a folder of rushes" : "or drop a drive or a folder").font(Theme.ui(10.5))
                        }
                        .foregroundStyle(dropHover ? Theme.accent : Theme.t3)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(dropHover ? Theme.accent : Theme.rgb(0x333333), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 10)
                    .dropDestination(for: URL.self) { urls, _ in
                        urls.forEach { model.addSourceFolder($0, mode: mode) }
                        return !urls.isEmpty
                    } isTargeted: { dropHover = $0 }
                }
            }
        }
        .background(Theme.b2)
        .sheet(isPresented: $browsing) {
            FolderBrowser(title: mode == .offload ? "Choose a card or a folder of rushes" : "Choose a drive or a folder to copy",
                          action: "Add") { model.addSourceFolder($0, mode: mode) }
        }
    }

    func hint(_ s: String) -> some View {
        Text(s).font(Theme.ui(11.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.top, 16)
    }
}

/// A card macOS could not mount. Nothing can be copied from it here; the point is that nobody formats it.
struct UnreadableCardRow: View {
    @EnvironmentObject var model: OffloadModel
    let card: UnreadableCard
    var body: some View {
        let known = card.sd.flatMap { model.failingCards.match(CardIdentity(sd: $0)) }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "sdcard.fill").font(.system(size: 15)).foregroundStyle(Theme.error).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(card.sd != nil ? "SD card" : "Card") · \(ByteCount.format(card.size))").font(Theme.ui(12.5, .semibold)).lineLimit(1)
                    Text("\(card.mediaName) · \(card.bsdName)" + (card.sd.map { String(format: " · serial %08X", $0.serial) } ?? ""))
                        .help("\(card.mediaName) · \(card.bsdName)" + (card.sd.map { " · " + CardIdentity(sd: $0).description } ?? ""))
                        .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(1)
                }
                Spacer(minLength: 4)
                Pill(text: known != nil ? "Failing card" : "Not readable", style: .error)
            }
            Text(known != nil
                 ? "Recorded as failing (\(known!.label)). Do not format it or record on it: keep it aside."
                 : "macOS found no file system it could read. The card is blank, formatted for another device, or failing. If it holds rushes, do not format it: keep it aside and recover it from an image.")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.error.opacity(0.07)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.error.opacity(0.35))))
        .padding(.horizontal, 10).padding(.vertical, 4)
    }
}

struct SourceCard: View {
    @EnvironmentObject var model: OffloadModel
    let source: SourceItem
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        let selected = model.selectedSourceID == source.id
        let status = model.status(of: source)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                CardIcon(kind: source.info.kind, media: source.info.media)
                VStack(alignment: .leading, spacing: 1) {
                    if editing {
                        TextField("Label", text: $draft, onCommit: { model.rename(source, to: draft); editing = false })
                            .textFieldStyle(.plain).font(Theme.ui(12.5, .semibold))
                    } else {
                        Text(source.label).font(Theme.ui(12.5, .semibold)).lineLimit(1)
                            .onTapGesture(count: 2) { draft = source.label; editing = true }
                            .help("Double-click to rename")
                    }
                    Text(subtitle).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Pill(text: status.0, style: status.1)
                    .help(model.failingRecord(for: source).map { "Recorded \($0.verdict == .unreliable ? "failing" : "worn") on \($0.date.formatted(date: .abbreviated, time: .omitted)): " + $0.findings.joined(separator: " ") } ?? "")
            }
            HStack {
                Text(source.info.clipCount > 0 ? "\(source.info.clipCount) \(source.info.media == .sound ? "files" : "clips")" : " ").lineLimit(1)
                Spacer()
                Text(sizeText)
            }
            .font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
            if let cap = source.capacity, cap > 0 {
                Bar(fraction: source.measuring ? 0 : Double(source.usedBytes) / Double(cap), color: Theme.rgb(0x5A5A5A))
            }
            if !model.settings.destinations(for: source.mode).isEmpty {
                FlowLinks(source: source)
            }
            Text("→ \(model.relativePath(for: source))/").font(Theme.mono(9.5)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.head)
                .help("Folder created on each destination")
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .raised()
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Theme.accent : Color.clear, lineWidth: 1.5))
        .padding(.horizontal, 10).padding(.bottom, 8)
        .contentShape(Rectangle())
        .onTapGesture { model.selectedSourceID = source.id }
        .draggable(source.id)
        .contextMenu {
            Button("Rename…") { draft = source.label; editing = true }
            Button(source.mode == .offload ? "Move to Copy (copy as it is)" : "Move to Offload (shoot card)") {
                model.move(source, to: source.mode == .offload ? .copy : .offload)
            }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([source.url]) }
            if source.isEjectable { Button("Eject") { model.requestEject(source) } }
            if let known = model.failingRecord(for: source) {
                Divider()
                Button("Forget that this card was found \(known.verdict == .unreliable ? "failing" : "worn")") { model.failingCards.forget(known.id) }
            }
            Divider()
            Button("Remove from sources") { model.removeSource(source) }
        }
    }

    var subtitle: String {
        if source.isFolder { return source.url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
        let what = source.info.formatDescription + (model.offloadsAsHDE(source) ? " → HDE" : "")
        return source.name == source.label ? what : "\(source.name) · \(what)"
    }

    var sizeText: String {
        // "…" while the files of a card that says it is full are measured.
        if let cap = source.capacity, cap > 0 { return "\(source.measuring ? "…" : ByteCount.format(source.usedBytes)) / \(ByteCount.format(cap))" }
        return source.usedBytes > 0 ? ByteCount.format(source.usedBytes) : "…"
    }
}

/// The card's links to destinations, in destination colours; click to toggle.
struct FlowLinks: View {
    @EnvironmentObject var model: OffloadModel
    let source: SourceItem
    var body: some View {
        HStack(spacing: 4) {
            ForEach(model.settings.destinations(for: source.mode)) { d in
                let on = source.targets.contains(d.id)
                Button { model.toggleLink(source: source, destination: d.id) } label: {
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2).fill(on ? d.kind.color : Theme.t3.opacity(0.4)).frame(width: 7, height: 7)
                        Text(d.name).lineLimit(1)
                    }
                    .font(Theme.ui(10)).foregroundStyle(on ? Theme.t1 : Theme.t3)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(on ? d.kind.color.opacity(0.14) : Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(on ? Color.clear : Theme.rgb(0x333333)))
                }
                .buttonStyle(.plain)
                .help(on ? "Copied to \(d.name). Click to leave it out." : "Click to copy to \(d.name) too")
            }
            Spacer(minLength: 0)
        }
    }
}

struct OtherDriveRow: View {
    @EnvironmentObject var model: OffloadModel
    let volume: MountedVolume
    @State private var browsing = false
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: volume.isNetwork ? "network" : "externaldrive").font(.system(size: 11)).foregroundStyle(Theme.t3).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(volume.name).font(Theme.ui(11.5)).lineLimit(1)
                Text("\(ByteCount.format(volume.used)) used · \(volume.format)").font(Theme.ui(10)).foregroundStyle(Theme.t3).lineLimit(1)
            }
            Spacer()
            Button("Copy") { model.addSourceFolder(volume.url, mode: .copy) }.buttonStyle(ConsoleButtonStyle(small: true))
                .help("Copy this drive as it is")
            Menu {
                Button("Copy this drive as it is") { model.addSourceFolder(volume.url, mode: .copy) }
                Button("Copy a folder from it…") { browsing = true }
                Button("Offload it as a shoot card") { model.addSourceFolder(volume.url, mode: .offload) }
                Button("Use as destination") { model.addDestination(volume.url, toProject: false) }
            } label: { Image(systemName: "ellipsis.circle").foregroundStyle(Theme.t2) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 12).frame(height: 36)
        .draggable(volume.url)
        .sheet(isPresented: $browsing) {
            FolderBrowser(title: "Choose a folder on \(volume.name)", action: "Copy", start: volume.url) { model.addSourceFolder($0, mode: .copy) }
        }
    }
}

struct CardIcon: View {
    let kind: CardInfo.Kind
    let media: CardInfo.Media
    var body: some View {
        let symbol: String = {
            switch media {
            case .sound: return "waveform"
            case .data: return kind == .photo ? "photo" : "externaldrive"
            case .camera: return kind == .red || kind == .arri ? "film" : "sdcard"
            }
        }()
        Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(Theme.t2)
            .frame(width: 26, height: 26).background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x2C2C2C)))
    }
}

// MARK: - Destinations

struct DestinationsPane: View {
    @EnvironmentObject var model: OffloadModel
    let mode: SourceMode
    @State private var dropHover = false
    @State private var connecting = false
    @State private var browsing = false
    @State private var addingCloud = false

    var body: some View {
        VStack(spacing: 0) {
            // OFFLOAD: the open project's settings. COPY: its own (it has no project). The rest is in Settings (⌘,).
            let tab = Binding(get: { model.paneTab[mode] ?? 0 }, set: { model.paneTab[mode] = $0 })
            PaneHeader(tabs: ["Destinations", mode == .offload ? "Project" : "Settings"], selected: tab,
                       note: tab.wrappedValue == 0 ? "\(model.settings.destinations(for: mode).count)" : "")
            ScrollView {
                if tab.wrappedValue == 0 { destinations } else { SettingsPanel(mode: mode) }
            }
        }
        .background(Theme.b2)
        .sheet(isPresented: $connecting) { ConnectShareSheet(toProject: mode == .offload).environmentObject(model) }
        .sheet(isPresented: $addingCloud) { CloudDestinationSheet(toProject: mode == .offload).environmentObject(model) }
        .sheet(isPresented: $browsing) {
            FolderBrowser(title: "Choose where copies go", action: "Add", allowsNewFolder: true) { model.addDestination($0, toProject: mode == .offload) }
        }
    }

    var destinations: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: mode == .offload ? "\(model.settings.project.name)'s cards go to" : "Copies go to", note: "drag a source here")
            ForEach(model.settings.destinations(for: mode)) { d in DestinationCard(destination: d, mode: mode) }
            if mode == .offload {
                let others = model.settings.destinations.filter { d in !model.settings.currentProject.destinationIDs.contains(d.id) }
                if !others.isEmpty {
                    Menu("Use a destination of another project or of COPY (\(others.count))") {
                        ForEach(others) { d in Button("\(d.name) — \(d.kind.title)") { model.addToProject(d) } }
                    }
                    .menuStyle(.borderlessButton).fixedSize().font(Theme.ui(11)).padding(.horizontal, 12).padding(.bottom, 4)
                }
            }
            HStack(spacing: 8) {
                Button { browsing = true } label: {
                    Text("Add a drive or folder…").font(Theme.ui(11)).foregroundStyle(dropHover ? Theme.accent : Theme.t3)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(dropHover ? Theme.accent : Theme.rgb(0x333333), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                }
                .buttonStyle(.plain)
                .dropDestination(for: URL.self) { urls, _ in urls.forEach { model.addDestination($0, toProject: mode == .offload) }; return !urls.isEmpty } isTargeted: { dropHover = $0 }
                Button { connecting = true } label: {
                    Label("Share", systemImage: "network").font(Theme.ui(11)).foregroundStyle(Theme.t3)
                        .frame(width: 86, height: 40)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.rgb(0x333333), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                }
                .buttonStyle(.plain).help("Connect to an SMB share; AlphaReplica mounts it again whenever it drops")
                Button { addingCloud = true } label: {
                    Label("Cloud", systemImage: "icloud.and.arrow.up").font(Theme.ui(11)).foregroundStyle(Theme.t3)
                        .frame(width: 80, height: 40)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.rgb(0x333333), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                }
                .buttonStyle(.plain).help("S3, Google Drive, OneDrive, Dropbox, Nextcloud, SFTP, FTP, iCloud Drive…: sent from the sealed drive copy, read back, sealed")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            SectionLabel(title: mode == .offload ? "Folder for shoot cards" : "Folder for copies")
            Text(model.templatePreview(mode)).font(Theme.mono(11)).foregroundStyle(Theme.t2)
                .padding(.horizontal, 12).lineLimit(2).truncationMode(.middle)
            Text(mode == .offload ? "Change it under Project." : "Change it under Settings.").font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 3)
        }
    }
}

struct DestinationCard: View {
    @EnvironmentObject var model: OffloadModel
    let destination: DestinationConfig
    var mode: SourceMode = .offload
    @State private var dropHover = false
    @State private var editingCloud = false

    var body: some View {
        if destination.isCloud { cloudCard } else { driveCard }
    }

    /// A cloud folder: no free space to show; how it is checked, and what is on its way there.
    var cloudCard: some View {
        let d = destination
        let c = d.cloud ?? CloudDestination(remote: "", path: "")
        let ups = model.jobs.flatMap(\.cloud).filter { $0.destinationID == d.id }
        let running = ups.filter { $0.state == .running }
        let queued = ups.filter { $0.state == .queued || $0.state == .waiting }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 3).fill(d.kind.color).frame(width: 10, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(d.name).font(Theme.ui(12.5, .semibold)).lineLimit(1)
                    Text(c.target.rcloneSpec).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(c.verification == .readBack ? "READ-BACK" : "PROVIDER")
                    .font(.system(size: 9, weight: .semibold)).tracking(0.5)
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .foregroundStyle(c.verification == .readBack ? d.kind.color : Theme.warn)
                    .background(RoundedRectangle(cornerRadius: 3).fill((c.verification == .readBack ? d.kind.color : Theme.warn).opacity(0.14)))
                    .help(c.verification == .readBack ? "Every file is downloaded again and hashed; sealed with an ASC MHL" : "The provider's checksum is compared, nothing downloaded: verified, not sealed")
            }
            HStack {
                Text("\(c.transfers) at a time" + (c.bandwidthLimit.isEmpty ? "" : " · ≤ \(c.bandwidthLimit)")).foregroundStyle(Theme.t2)
                Spacer(minLength: 6)
                if !running.isEmpty || !queued.isEmpty {
                    Text("\(running.count) sending" + (queued.isEmpty ? "" : " · \(queued.count) waiting")).foregroundStyle(Theme.t2)
                }
            }
            .font(Theme.mono(10.5)).lineLimit(1).minimumScaleFactor(0.8)
            if let p = c.target.problem {
                Text("Cannot be used: \(p)").font(Theme.ui(10.5)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .raised()
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(dropHover ? d.kind.color : Color.clear, lineWidth: 1.5))
        .padding(.horizontal, 10).padding(.bottom, 8)
        .dropDestination(for: String.self) { ids, _ in model.link(sourceIDs: ids, to: d.id); return !ids.isEmpty } isTargeted: { dropHover = $0 }
        .contextMenu {
            Button("Edit…") { editingCloud = true }
            Toggle("Every new shoot card goes here", isOn: Binding(get: { d.receivesEveryCard }, set: { v in
                if let i = model.settings.destinations.firstIndex(where: { $0.id == d.id }) { model.settings.destinations[i].receivesEveryCard = v }
            }))
            Divider()
            removeButtons(d)
        }
        .onTapGesture(count: 2) { editingCloud = true }
        .sheet(isPresented: $editingCloud) { CloudDestinationSheet(editing: d).environmentObject(model) }
    }

    /// OFFLOAD: the project stops using it (COPY and other projects keep it). COPY: forgotten everywhere.
    @ViewBuilder func removeButtons(_ d: DestinationConfig) -> some View {
        if mode == .offload {
            Button("Remove from \(model.settings.project.name)") { model.removeFromProject(d) }
        } else {
            Button("Remove destination") { model.removeDestination(d) }
        }
    }

    @ViewBuilder var driveCard: some View {
        let d = destination
        let online = model.isOnline(d)
        let space = model.space(of: d)
        let queued = model.queuedBytes(for: d)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 3).fill(d.kind.color).frame(width: 10, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(d.name).font(Theme.ui(12.5, .semibold)).lineLimit(1)
                    Text(d.remoteURL.map(SMBAddress.redacted) ?? d.path).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if online {
                    Menu {
                        ForEach(DestinationKind.local) { k in
                            Button { model.setKind(k, for: d) } label: { Text(k == d.kind ? "✓ \(k.title)" : k.title) }
                        }
                    } label: {
                        HStack(spacing: 3) { Text(d.kind.short); Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)) }
                            .font(.system(size: 9, weight: .semibold)).tracking(0.5)
                            .padding(.horizontal, 5).padding(.vertical, 3)
                            .foregroundStyle(d.kind.color)
                            .background(RoundedRectangle(cornerRadius: 3).fill(d.kind.color.opacity(0.14)))
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help("What this destination is. It sets its colour everywhere.")
                } else {
                    Pill(text: d.remoteURL != nil ? "Reconnecting" : "Offline", style: .warn)
                }
            }
            if let s = space, s.total > 0, online {
                GeometryReader { g in
                    let used = Double(s.total - min(s.free, s.total)) / Double(s.total)
                    let q = min(Double(queued) / Double(s.total), 1 - used)
                    HStack(spacing: 0) {
                        Rectangle().fill(d.kind.color).frame(width: g.size.width * used)
                        Rectangle().fill(d.kind.color.opacity(0.4)).frame(width: g.size.width * q)
                        Spacer(minLength: 0)
                    }
                    .background(Theme.rgb(0x111111))
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                }
                .frame(height: 4)
                HStack {
                    Text("\(ByteCount.format(s.free)) free of \(ByteCount.format(s.total))").foregroundStyle(Theme.t2)
                    Spacer(minLength: 6)
                    if queued > 0 {
                        Text(queued > s.free ? "needs \(ByteCount.format(queued))" : "+\(ByteCount.format(queued)) queued")
                            .foregroundStyle(queued > s.free ? Theme.error : Theme.t2)
                    }
                }
                .font(Theme.mono(10.5)).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .raised()
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(dropHover ? d.kind.color : Color.clear, lineWidth: 1.5))
        .padding(.horizontal, 10).padding(.bottom, 8)
        .dropDestination(for: String.self) { ids, _ in model.link(sourceIDs: ids, to: d.id); return !ids.isEmpty } isTargeted: { dropHover = $0 }
        .contextMenu {
            Picker("Kind", selection: Binding(get: { d.kind }, set: { model.setKind($0, for: d) })) {
                ForEach(DestinationKind.local) { Text($0.title).tag($0) }
            }
            Toggle("Every new shoot card goes here", isOn: Binding(get: { d.receivesEveryCard }, set: { v in
                if let i = model.settings.destinations.firstIndex(where: { $0.id == d.id }) { model.settings.destinations[i].receivesEveryCard = v }
            }))
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([d.url]) }
            Divider()
            removeButtons(d)
        }
    }
}

struct ConnectShareSheet: View {
    @EnvironmentObject var model: OffloadModel
    @Environment(\.dismiss) private var dismiss
    /// Added from OFFLOAD: the open project uses it too.
    var toProject = true
    @State private var url = "smb://"
    @State private var user = ""
    @State private var password = ""
    @State private var folder = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect to a network share").font(Theme.ui(15, .semibold))
            Text("AlphaReplica mounts the share without a system dialog and mounts it again whenever it drops. The password goes to your login keychain.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Share", text: $url, prompt: Text("smb://192.0.2.10/PROJECTS"))
                TextField("Folder inside (optional)", text: $folder, prompt: Text("EXPORTS"))
                TextField("User", text: $user, prompt: Text("guest if empty"))
                SecureField("Password", text: $password)
            }
            .formStyle(.grouped)
            HStack {
                if busy { ProgressView().controlSize(.small); Text("Connecting…").foregroundStyle(Theme.t2) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect") {
                    busy = true
                    Task {
                        await model.connectShare(url.trimmingCharacters(in: .whitespaces), user: user, password: password,
                                                 subpath: folder.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), toProject: toProject)
                        busy = false
                        if model.lastError == nil { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction).disabled(busy || !url.lowercased().hasPrefix("smb://") || url.count < 8)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

struct SettingsPanel: View {
    @EnvironmentObject var model: OffloadModel
    let mode: SourceMode
    /// OFFLOAD: the open project's. COPY: the preferences' (COPY has no project).
    var preset: Binding<Preset> { mode == .offload ? $model.settings.preset : $model.settings.copyPreset }

    var templateBinding: Binding<String> {
        Binding(get: { model.template(for: mode).pattern },
                set: { v in if mode == .offload { model.settings.preset.folderTemplate = FolderTemplate(v) } else { model.settings.copyPreset.dataTemplate = FolderTemplate(v) } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if mode == .offload {
                projectSection
            } else {
                Text("COPY has no project: these settings are COPY's, on this Mac.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 10).fixedSize(horizontal: false, vertical: true)
                let signer = model.settings.preferences.operatorName
                HStack(spacing: 8) {
                    Text(signer.isEmpty ? "No operator signs COPY's certificates yet." : "Signed by \(signer).")
                        .font(Theme.ui(11)).foregroundStyle(signer.isEmpty ? Theme.warn : Theme.t2)
                    SettingsButton(title: "Change…", tab: .general).buttonStyle(ConsoleButtonStyle(small: true))
                }
                .padding(.horizontal, 12).padding(.top, 6)
            }
            SectionLabel(title: mode == .offload ? "Folder for shoot cards" : "Folder for copies")
            TextField("", text: templateBinding)
                .textFieldStyle(.plain).font(Theme.mono(11))
                .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x121212)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2A2A2A))))
                .padding(.horizontal, 12)
            let problems = model.template(for: mode).problems()
            Text(problems.isEmpty ? model.templatePreview(mode) : problemText(problems))
                .font(Theme.mono(10.5)).foregroundStyle(problems.isEmpty ? Theme.t3 : Theme.error)
                .padding(.horizontal, 12).padding(.top, 5).lineLimit(2)
            Menu("Insert a token") {
                ForEach(FolderTemplate.tokens, id: \.token) { t in
                    Button("\(t.token)  \(t.meaning)") { templateBinding.wrappedValue += t.token }
                }
            }
            .menuStyle(.borderlessButton).fixedSize().font(Theme.ui(11)).padding(.horizontal, 12).padding(.top, 6)
            if mode == .copy {
                Text("{card} is the source's name: a drive or folder lands as it is at the root of each destination.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 4).fixedSize(horizontal: false, vertical: true)
            }

            SectionLabel(title: "Verification")
            Picker("", selection: preset.verification) {
                Text("Size only").tag(VerificationMode.sizeOnly)
                Text("Read back every copy").tag(VerificationMode.readBack)
            }
            .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12)
            Text(preset.wrappedValue.verification == .readBack
                 ? "Each copy is read back from the drive and compared. Only then is it sealed with an ASC MHL."
                 : "Fast, but nothing proves the copies are intact. Copies are not sealed.")
                .font(Theme.ui(10.5)).foregroundStyle(preset.wrappedValue.verification == .readBack ? Theme.t3 : Theme.warn)
                .padding(.horizontal, 12).padding(.top, 5).fixedSize(horizontal: false, vertical: true)
            Toggle("Re-read the source after copying", isOn: preset.rereadSource).toggleStyle(.checkbox).padding(.horizontal, 12).padding(.top, 8)
                .help("After the copy, every file of the card is read a second time and its checksum compared with the first read. A card or reader that returns different data from one read to the next is failing: its copies all match what was read, so only a second read shows it. Takes as long as reading the card again. Without it, pieces of every file are still read twice, and the whole card is re-read when they differ.")
            if preset.wrappedValue.rereadSource && preset.wrappedValue.hdeOffload {
                Text("Not done when ARRIRAW is offloaded as HDE: ARRI's transcoder reads the card once, and the certificate says the card was not re-read.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.warn)
                    .padding(.horizontal, 12).padding(.top, 3).fixedSize(horizontal: false, vertical: true)
            }

            SectionLabel(title: "Checksums", note: "first one is read back")
            ForEach([HashAlgorithm.xxh128, .xxh64, .md5, .sha1], id: \.self) { a in
                Toggle(isOn: Binding(get: { preset.wrappedValue.algorithms.contains(a) }, set: { on in
                    var list = preset.wrappedValue.algorithms
                    if on { if !list.contains(a) { list.append(a) } } else { list.removeAll { $0 == a } }
                    if list.isEmpty { list = [.xxh128] }
                    list.sort { ($0 == .xxh128 ? 0 : 1, $0) < ($1 == .xxh128 ? 0 : 1, $1) }
                    preset.wrappedValue.algorithms = list
                })) {
                    HStack {
                        Text(a.name).font(Theme.mono(11.5))
                        Text(hint(a)).font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
                    }
                }
                .toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 2)
            }

            if mode == .offload {
                SectionLabel(title: "ARRIRAW", note: "ALEXA 35, 265")
                Toggle("Offload ARRIRAW as HDE", isOn: preset.hdeOffload).toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 2)
                    .help("HDE is lossless and about 40 % smaller. ARRI's transcoder reads each card once and writes the HDE to every destination at the same time.")
                Text(ARRIHDE.tool == nil
                     ? "ARRI's arrirawhde is not installed: copy it to /usr/local/bin (ARRIRAW HDE Transcoder, free from arri.com)."
                     : preset.wrappedValue.hdeOffload
                        ? "Every destination gets the HDE only, read back and sealed. The ARRIRAW stays on the card: keep it until the HDE has passed QC."
                        : "Lossless, about 40 % smaller. Every destination would get the HDE only, encoded once from the card.")
                    .font(Theme.ui(10.5)).foregroundStyle(ARRIHDE.tool == nil && preset.wrappedValue.hdeOffload ? Theme.warn : Theme.t3)
                    .padding(.leading, 32).padding(.trailing, 12).padding(.vertical, 2).fixedSize(horizontal: false, vertical: true)
            }

            SectionLabel(title: "After seal")
            Toggle("Write a copy certificate (PDF, CSV, JSON)", isOn: preset.writeCertificate).toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 2)
            if mode == .offload {
                Toggle("Picture report: 3 stills and clip details", isOn: preset.pictureReport).toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 2)
                    .help(ClipAnalyzer.ffprobe == nil ? "Install ffmpeg (brew install ffmpeg) to read MXF and most pro formats; without it only QuickTime-readable clips get stills." : "Uses ffprobe/ffmpeg found on this Mac")
                HStack(spacing: 8) {
                    Text(ClipAnalyzer.ffprobe == nil ? "ffmpeg is not installed: only QuickTime-readable clips get stills." : "What reads clips on this Mac:")
                        .font(Theme.ui(10.5)).foregroundStyle(ClipAnalyzer.ffprobe == nil ? Theme.warn : Theme.t3).fixedSize(horizontal: false, vertical: true)
                    SettingsButton(title: "Media tools…", tab: .media).buttonStyle(ConsoleButtonStyle(small: true))
                }
                .padding(.leading, 32).padding(.trailing, 12).padding(.vertical, 2)
                Toggle("Eject the card once it is sealed", isOn: preset.ejectWhenSealed).toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 2)
                projectFile
            }
            Text("Notifications, cloud accounts, tape drive, updates: AlphaReplica › Settings… (⌘,)")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 14).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 16)
        }
        .font(Theme.ui(11.5))
    }

    /// Name, shoot day, DIT, card numbering and night shoots: what "Edit project…" used to hold.
    var projectSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Project", note: "OFFLOAD")
            row("Name") { field($model.settings.project.name, "FEATURE_2027") }
            row("Shoot day") { field($model.settings.project.shootDay, "DAY01") }
            row("DIT") { field($model.settings.project.operatorName, "Signs this project's certificates") }
            row("Camera") { field($model.settings.project.cameraLetter, "A") }
            row("Next card") {
                Stepper("\(model.settings.project.cameraLetter)\(String(format: "%03d", model.settings.project.nextCounter))",
                        value: $model.settings.project.nextCounter, in: 1...999).font(Theme.mono(11.5))
            }
            hint("For cards that carry no name of their own.")
            row("New day at") {
                Stepper(String(format: "%02d:00", model.settings.preset.dayRolloverHour), value: $model.settings.preset.dayRolloverHour, in: 0...12)
                    .font(Theme.mono(11.5))
            }
            hint("Cards copied before this hour count for the day before (night shoots).")
        }
    }

    /// Where the project is saved, and the way to it.
    var projectFile: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Project file")
            let file = model.settingsFolder.flatMap { AppSettings.projectURL(model.settings.currentProject.id, in: $0) }
            Text(file?.lastPathComponent ?? "Not saved yet")
                .font(Theme.mono(11)).foregroundStyle(Theme.t2).padding(.horizontal, 12).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 8) {
                Button("Show in Finder") { model.showProjectInFinder() }
                Button("Export…") { ProjectPanels.export(model) }
            }
            .buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12).padding(.top, 6)
        }
    }

    func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack {
            Text(label).font(Theme.ui(11.5)).foregroundStyle(Theme.t2).frame(width: 72, alignment: .leading)
            content()
        }
        .padding(.horizontal, 12).padding(.vertical, 2)
    }

    func hint(_ text: String) -> some View {
        Text(text).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.leading, 96).padding(.trailing, 12).padding(.bottom, 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    func field(_ text: Binding<String>, _ prompt: String) -> some View {
        TextField("", text: text, prompt: Text(prompt))
            .textFieldStyle(.plain).font(Theme.ui(11.5))
            .padding(6).background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x121212)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2A2A2A))))
    }

    func hint(_ a: HashAlgorithm) -> String {
        switch a {
        case .xxh128: return "fastest, recommended"
        case .xxh64: return "for Canister and older MHL tools"
        case .md5: return "when a lab asks for it · slower"
        case .sha1: return "slower"
        default: return ""
        }
    }

    func problemText(_ p: [FolderTemplate.Problem]) -> String {
        p.map {
            switch $0 {
            case .unknownToken(let t): return "Unknown token \(t)"
            case .unclosedBrace: return "A { is not closed"
            case .empty: return "The template is empty: sources go straight into the destination"
            case .escapesDestination: return "“..” is not allowed"
            }
        }.joined(separator: " · ")
    }
}


/// Which programs can read which clips on this Mac — ffmpeg, vendor tools, installed plugins.
struct ReadersList: View {
    @State private var tick = 0
    @State private var showTools = false
    var body: some View {
        let _ = tick
        let plugins = ExternalPlugin.scan(MediaProviders.pluginFolder)
        let strays = MediaTools.strays()
        VStack(alignment: .leading, spacing: 3) {
            // Each tool with the file actually run, so a surprise location is visible.
            row("ffmpeg / ffprobe", ClipAnalyzer.ffprobe != nil, "ProRes, H.264, HEVC, DNx, XAVC, MXF", "brew install ffmpeg", path: ClipAnalyzer.ffprobe)
            row("REDline", REDlineProvider().isAvailable, "R3D", "RAW tools…", path: REDlineProvider().tool)
            row("ARRI Reference Tool", ARRIReferenceToolProvider().isAvailable, "ARRIRAW, HDE, ARRICORE", "RAW tools…",
                path: ARRIReferenceToolProvider().tool)
            let sony = SonyRAWViewerProvider()
            row("Sony RAW Viewer", sony.isAvailable, "X-OCN", "RAW tools…", path: sony.tool)
            ForEach(plugins.plugins, id: \.id) { p in
                row(p.name, p.isAvailable, p.extensions.sorted().joined(separator: ", ").uppercased(), "plugin not executable", path: p.executable)
            }
            ForEach(plugins.refused, id: \.folder) { r in
                row("Plugin “\(r.folder)”", false, "not loaded", r.why)
            }
            ForEach(strays, id: \.folder) { s in
                Text("\(s.tool.name) is in the Plugins folder, where it is not used: install it from RAW tools.")
                    .font(Theme.ui(10)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("RAW tools…") { showTools = true }
                Button("Reload") { MediaProviders.reload(); tick += 1 }
            }
            .buttonStyle(ConsoleButtonStyle(small: true)).padding(.top, 4)
        }
        .padding(.vertical, 4)
        .sheet(isPresented: $showTools, onDismiss: { MediaProviders.reload(); tick += 1 }) { MediaToolsSheet() }
    }

    func row(_ name: String, _ ok: Bool, _ formats: String, _ fix: String, path: URL? = nil) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(ok ? Theme.ok : Theme.t3).font(.system(size: 10))
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(Theme.ui(11, .medium)).foregroundStyle(ok ? Theme.t1 : Theme.t2)
                Text(ok ? formats : "\(formats) — \(fix)").font(Theme.ui(10)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                if ok, let path {
                    Text(path.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(Theme.mono(9.5)).foregroundStyle(Theme.t3)
                        .lineLimit(1).truncationMode(.middle).help(path.path)
                }
            }
        }
    }
}
