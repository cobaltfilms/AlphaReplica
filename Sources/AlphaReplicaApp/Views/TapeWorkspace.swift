import SwiftUI
import ReplicaEngine
import ReplicaTape

struct TapeWorkspace: View {
    @EnvironmentObject var app: OffloadModel
    @EnvironmentObject var tape: TapeModel

    var body: some View {
        HStack(spacing: 1) {
            CataloguePane().frame(width: 400)
            SessionPane().frame(minWidth: 480, maxWidth: .infinity)
            DrivePane().frame(width: 330)
        }
        .background(Theme.line)
        .onAppear { if tape.preflight.isEmpty { tape.refreshDrive() } }
    }
}

// MARK: - Catalogue and restore

struct CataloguePane: View {
    @EnvironmentObject var tape: TapeModel
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(tabs: ["Tapes", "Find & restore"], selected: $tab, note: "\(tape.tapes.count) in catalogue")
            if tab == 0 { tapesList } else { finder }
        }
        .background(Theme.b2)
    }

    var tapesList: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(tape.tapes, id: \.name) { t in TapeRow(t: t, loaded: t.name == tape.loadedTape) }
                    if tape.tapes.isEmpty {
                        Text("No tape yet. Import Canister's catalogues to start with the full history, or write a first tape.")
                            .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Button("Import from Canister…") {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                    p.message = "Choose Canister's data folder (it contains Catalogs and Media Hash Lists)."
                    if p.runModal() == .OK, let u = p.url { tape.importCanister(u) }
                }
                Spacer()
                Button("Export") { tape.export() }.help("Write tapes.json and tapes/<TAPE>.jsonl for Cockpit and other tools")
            }
            .buttonStyle(ConsoleButtonStyle(small: true)).padding(10)
            .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        }
    }

    var finder: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.t3)
                TextField("Clip, folder or film name", text: $tape.query).textFieldStyle(.plain).onSubmit { tape.search() }
            }
            .font(Theme.ui(12)).padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x121212)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2A2A2A))))
            .padding(10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(tape.results, id: \.path) { r in
                        let key = "\(r.tape)\u{1}\(r.path)"
                        Toggle(isOn: Binding(get: { tape.selected.contains(key) }, set: { on in if on { tape.selected.insert(key) } else { tape.selected.remove(key) } })) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text((r.path as NSString).lastPathComponent).font(Theme.mono(11)).lineLimit(1)
                                Text("\(r.tape) · \(ByteCount.format(r.size)) · \((r.path as NSString).deletingLastPathComponent)")
                                    .font(Theme.ui(10)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 4)
                    }
                    if tape.results.isEmpty && !tape.query.isEmpty {
                        Text("Nothing found. Press Return to search.").font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(14)
                    }
                }
            }
            HStack {
                Text("\(tape.selected.count) selected").font(Theme.ui(11)).foregroundStyle(Theme.t3)
                Spacer()
                Button("Restore…") {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                    p.prompt = "Restore here"
                    if p.runModal() == .OK, let u = p.url { tape.restoreSelected(to: u) }
                }
                .buttonStyle(ConsoleButtonStyle(small: true)).disabled(tape.selected.isEmpty || tape.busy != nil)
            }
            .padding(10).overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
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
                    Pill(text: t.origin == "canister" ? "Canister" : "Replica", style: t.origin == "canister" ? .neutral : .accent)
                }
                if cap > 0 { Bar(fraction: Double(t.used) / Double(cap), color: loaded ? Theme.lto : Theme.rgb(0x5A5A5A)) }
                Text("\(t.fileCount) file\(t.fileCount == 1 ? "" : "s") · \(ByteCount.format(t.used))\(cap > 0 ? " of \(ByteCount.format(cap))" : "")\(t.location.isEmpty ? "" : " · \(t.location)")")
                    .font(Theme.mono(10)).foregroundStyle(Theme.t3)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        .contextMenu {
            Button("Print label…") { tape.writeLabel(t.name); if let l = tape.lastLabel { NSWorkspace.shared.open(l) } }
            Button("Search this tape") { tape.query = t.name + "/"; tape.results = (try? tape.catalog?.files(onTape: t.name)) ?? [] }
        }
    }
}

// MARK: - Session

struct SessionPane: View {
    @EnvironmentObject var tape: TapeModel
    @State private var tab = 0
    @State private var logTab = 0
    @State private var dropHover = false

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(tabs: ["Session"], selected: $tab, note: tape.busy ?? "")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if tape.cockpit != nil {
                        SectionLabel(title: "From Cockpit", note: "\(tape.compositions.count) ready")
                        ForEach(tape.compositions) { c in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.name).font(Theme.ui(12, .semibold))
                                    Text("\(c.items.count) items · \(ByteCount.format(c.bytes))\(c.author.map { " · \($0)" } ?? "")")
                                        .font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
                                }
                                Spacer()
                                Button("Use") { tape.use(c) }.buttonStyle(ConsoleButtonStyle(small: true))
                            }
                            .padding(.horizontal, 12).padding(.vertical, 6)
                        }
                        Button("Refresh") { tape.fetchCompositions() }.buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12)
                    }

                    SectionLabel(title: "To archive", note: "never split across tapes")
                    let onTape = Dictionary(tape.units.isEmpty ? [] : tape.plan.assignments.flatMap { a in a.units.map { ($0, a.tape) } },
                                            uniquingKeysWith: { a, _ in a })
                    ForEach(tape.units) { u in
                        let pathOK = (try? TapePath.validate(u.pathOnTape)) != nil
                        HStack {
                            Image(systemName: "folder").foregroundStyle(Theme.t3)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(u.name).font(Theme.ui(12, .semibold)).lineLimit(1)
                                // Where it is read from and where it lands: a composition decides both.
                                Text("from \(u.source.path)").font(Theme.mono(10)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                                    .help(u.source.path)
                                Text("to \(onTape[u.name] ?? "tape"):/\(u.pathOnTape)").font(Theme.mono(10))
                                    .foregroundStyle(pathOK ? Theme.t2 : Theme.error).lineLimit(1).truncationMode(.middle)
                                    .help(pathOK ? "Folder on the tape" : "Not a plain folder path on the tape: this unit will be refused")
                            }
                            Spacer()
                            Text(u.bytes > 0 ? ByteCount.format(u.bytes) : "…").font(Theme.mono(11)).foregroundStyle(Theme.t2)
                            Button { tape.units.removeAll { $0.id == u.id } } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain).foregroundStyle(Theme.t3).disabled(tape.busy != nil)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 5)
                    }
                    Text("Drop folders to archive (films, shoot days)")
                        .font(Theme.ui(11)).foregroundStyle(dropHover ? Theme.accent : Theme.t3)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(dropHover ? Theme.accent : Theme.rgb(0x333333), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .dropDestination(for: URL.self) { urls, _ in urls.forEach { tape.addUnit($0) }; return !urls.isEmpty } isTargeted: { dropHover = $0 }

                    if !tape.units.isEmpty { PlanView() }
                }
            }
            PaneHeader(tabs: ["Log"], selected: $logTab, note: "")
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

struct PlanView: View {
    @EnvironmentObject var tape: TapeModel
    var body: some View {
        let plan = tape.plan
        let cap = Double(LTOGeneration.usable(tape.settings.generation))
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(title: "Plan", note: plan.newTapesNeeded > 0 ? "\(plan.newTapesNeeded) new tape\(plan.newTapesNeeded == 1 ? "" : "s")" : "")
            ForEach(plan.assignments, id: \.tape) { a in
                let now = tape.writableNow?.tape == a.tape
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(a.tape).font(Theme.mono(11.5, .semibold))
                        if a.isNew { Pill(text: "New", style: .neutral) }
                        if now { Pill(text: tape.loadedTape == nil ? "Blank tape in drive" : "In drive", style: .warn) }
                        Spacer()
                        Text(ByteCount.format(a.bytes)).font(Theme.mono(11)).foregroundStyle(Theme.t2)
                    }
                    let already = Double(tape.tapes.first { $0.name == a.tape }?.used ?? 0)
                    GeometryReader { g in
                        HStack(spacing: 0) {
                            Rectangle().fill(Theme.rgb(0x5A5A5A)).frame(width: g.size.width * min(1, already / cap))
                            Rectangle().fill(Theme.lto.opacity(now ? 1 : 0.45)).frame(width: max(4, g.size.width * min(1, Double(a.bytes) / cap)))
                            Spacer(minLength: 0)
                        }
                        .background(Theme.rgb(0x111111)).clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    .frame(height: 8)
                    .help(already > 0 ? "Grey: already on the tape. Orange: this session." : "This session")
                    Text(a.units.joined(separator: " · ")).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(2)
                }
                .padding(.horizontal, 12)
            }
            ForEach(plan.tooBig, id: \.self) { u in
                Text("✗ \(u) is larger than a whole LTO-\(tape.settings.generation); split it into folders first.")
                    .font(Theme.ui(11)).foregroundStyle(Theme.error).padding(.horizontal, 12)
            }
            HStack {
                if let a = tape.writableNow {
                    Button(a.isNew && tape.loadedTape == nil ? "Format \(a.tape) and write" : "Write \(a.tape)") { tape.write() }
                        .buttonStyle(ConsoleButtonStyle(primary: true)).disabled(tape.busy != nil)
                } else if let first = plan.assignments.first {
                    Text("Insert \(first.tape)\(first.isNew ? " (a blank tape)" : ""), then check the drive.")
                        .font(Theme.ui(11.5)).foregroundStyle(Theme.warn)
                }
                if tape.busy != nil { Button("Stop") { tape.stop() }.buttonStyle(ConsoleButtonStyle()) }
                Spacer()
                if let p = tape.progress, p.totalBytes > 0 {
                    Text("\(Int(Double(p.phase == .verifying ? (p.destinationBytes.first ?? 0) : p.sourceBytesRead) / Double(p.totalBytes) * 100)) % · \(p.phase == .verifying ? "verifying" : "writing")")
                        .font(Theme.mono(11)).foregroundStyle(Theme.t2)
                }
            }
            .padding(12)
        }
    }
}

// MARK: - Drive and settings

struct DrivePane: View {
    @EnvironmentObject var app: OffloadModel
    @EnvironmentObject var tape: TapeModel
    @State private var tab = 0
    @State private var flashing: TapeHardware?
    @State private var cockpitToken = Keychain.get("cockpit-token") ?? ""

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(tabs: ["Drive", "Maintenance", "Settings"], selected: $tab)
            ScrollView {
                if tab == 0 { drive } else if tab == 1 { maintenance } else { settings }
            }
        }
        .background(Theme.b2)
        .onAppear { tape.refreshMaintenance() }
        .sheet(item: $flashing) { hw in FirmwareUpdateSheet(drive: hw).environmentObject(tape) }
    }

    var drive: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: tape.isSimulated ? "Simulated library" : "LTFS drive \(tape.settings.drive)")
            HStack {
                Circle().fill(tape.loadedTape != nil || tape.driveStatus.hasPrefix("Blank") ? Theme.ok : Theme.warn).frame(width: 7, height: 7)
                Text(tape.driveStatus).font(Theme.ui(11.5)).lineLimit(3)
            }
            .padding(.horizontal, 12)
            if tape.isSimulated {
                Picker("Tape in drive", selection: $tape.simulatedLoad) {
                    Text("Blank tape").tag(String?.none)
                    ForEach(tape.tapes.filter { $0.origin == "replica" }, id: \.name) { Text($0.name).tag(String?.some($0.name)) }
                }
                .padding(.horizontal, 12).padding(.top, 8)
            }
            Button("Check the drive") { tape.refreshDrive() }.buttonStyle(ConsoleButtonStyle(small: true)).padding(12)

            SectionLabel(title: "Preflight")
            ForEach(tape.preflight, id: \.title) { c in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: c.state == .ok ? "checkmark.circle.fill" : c.state == .warning ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(c.state == .ok ? Theme.ok : c.state == .warning ? Theme.warn : Theme.error)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.title).font(Theme.ui(11.5, .semibold))
                        Text(c.detail).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 3)
            }
            if !tape.isSimulated {
                Text("LTFS support follows the LTFS 2.4 reference tools (ltfs, mkltfs). It has not yet been run against a physical drive: try it first on a scratch tape.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.warn).padding(12).fixedSize(horizontal: false, vertical: true)
            }
            if let l = tape.lastLabel {
                SectionLabel(title: "Last label")
                Button(l.lastPathComponent) { NSWorkspace.shared.open(l) }.buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12)
            }
        }
    }

    var maintenance: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Drives", note: "read from macOS, not opened")
            if tape.hardware.isEmpty {
                Text("No tape drive in macOS's SAS inventory.").font(Theme.ui(11)).foregroundStyle(Theme.t3).padding(.horizontal, 12)
            }
            ForEach(tape.hardware, id: \.self) { hw in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(hw.vendor) \(hw.model)").font(Theme.ui(12, .semibold))
                        Spacer()
                        firmwarePill(hw)
                    }
                    Text("Firmware \(hw.firmware) · \(hw.adapter ?? "")").font(Theme.ui(10.5)).foregroundStyle(Theme.t3).lineLimit(2)
                    if let note = firmwareNote(hw) { Text(note).font(Theme.ui(10.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true) }
                    HStack {
                        if let e = tape.firmware.entry(for: hw), let u = URL(string: e.downloadPage) {
                            Button("Firmware page") { NSWorkspace.shared.open(u) }
                        }
                        Button("Update firmware…") { flashing = hw }.disabled(hw.vendor.uppercased().hasPrefix("HP"))
                    }
                    .buttonStyle(ConsoleButtonStyle(small: true))
                }
                .padding(10).raised().padding(.horizontal, 10).padding(.bottom, 6)
            }

            SectionLabel(title: "Software")
            if let c = tape.components {
                component("macFUSE", c.macFUSE.installed,
                          c.macFUSE.loaded ? "loaded" : c.macFUSE.staged ? "waiting for approval in System Settings › Privacy & Security, then a restart" : c.macFUSE.installed != nil ? "installed but not loaded — restart, or approve it in System Settings" : "LTFS mounts through it",
                          latest: tape.latest?.macFUSE, action: nil)
                if let l = tape.latest?.macFUSE, l != c.macFUSE.installed {
                    HStack {
                        Button(tape.installing ?? "Download and check macFUSE \(l)") { tape.installMacFUSE() }
                            .buttonStyle(ConsoleButtonStyle(small: true)).disabled(tape.installing != nil)
                        Text("Official release from GitHub. Opened only if its SHA-256 matches and it is signed by macFUSE's developer (team \(MacFUSEInstaller.teamID)); kept quarantined so macOS checks it too.")
                            .font(Theme.ui(10)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 32).padding(.bottom, 4)
                }
                ForEach(c.ltfs, id: \.path) { l in
                    component("LTFS (\(l.origin))", l.version, l.path, latest: nil, action: nil)
                }
                if c.ltfs.isEmpty {
                    component("LTFS", nil, "Install the LTFS that comes with Canister or with your drive's vendor (IBM, HPE, Quantum).", latest: nil,
                              action: ("Quantum LTFS", URL(string: "https://www.quantum.com/en/service-support/downloads-and-firmware/lto-std/")!))
                }
                if let o = tape.latest?.ltfsOpenSource {
                    Text("Latest open-source LTFS release: \(o). Canister ships 2.4.8.2; prefer a build signed by Hedge or your drive's vendor.")
                        .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.vertical, 2).fixedSize(horizontal: false, vertical: true)
                }
                component("ITDT", c.itdt?.version, c.itdt?.path ?? "IBM Tape Diagnostic Tool — only needed to update drive firmware.", latest: "9.6.3",
                          action: ("Get ITDT", URL(string: "https://www.quantum.com/en/service-support/downloads-and-firmware/lto-std/")!))
            } else {
                ProgressView().padding(12)
            }
            Text("Firmware catalogue \(tape.firmware.updated). Put a newer firmware.json in Application Support/AlphaReplica to update it without a new build.")
                .font(Theme.ui(10)).foregroundStyle(Theme.t3).padding(12).fixedSize(horizontal: false, vertical: true)
            Button("Check again") { tape.refreshMaintenance() }.buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12)
            Spacer(minLength: 16)
        }
    }

    func firmwarePill(_ hw: TapeHardware) -> some View {
        switch tape.firmware.status(of: hw) {
        case .upToDate: return Pill(text: "Latest", style: .ok)
        case .updateAvailable(_, let l): return Pill(text: "\(l) available", style: .warn)
        case .newerThanCatalogue: return Pill(text: "Newer", style: .ok)
        case .vendorLocked: return Pill(text: "Vendor", style: .neutral)
        case .unknown: return Pill(text: "Unknown", style: .neutral)
        }
    }

    func firmwareNote(_ hw: TapeHardware) -> String? {
        switch tape.firmware.status(of: hw) {
        case .updateAvailable(let c, let l): return "\(c) → \(l). Updates are advisory; read the release notes first."
        case .vendorLocked(let n), .unknown(let n): return n
        default: return nil
        }
    }

    func component(_ name: String, _ version: String?, _ detail: String, latest: String?, action: (String, URL)?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: version == nil ? "circle.dashed" : (latest != nil && latest != version ? "arrow.up.circle.fill" : "checkmark.circle.fill"))
                .foregroundStyle(version == nil ? Theme.t3 : (latest != nil && latest != version ? Theme.warn : Theme.ok))
            VStack(alignment: .leading, spacing: 1) {
                Text("\(name) \(version ?? "not installed")" + (latest.map { $0 != version ? " · latest \($0)" : "" } ?? ""))
                    .font(Theme.ui(11.5, .medium))
                Text(detail).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                if let (title, url) = action, version == nil || (latest != nil && latest != version) {
                    Button(title) { NSWorkspace.shared.open(url) }.buttonStyle(ConsoleButtonStyle(small: true)).padding(.top, 3)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }

    var settings: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Drive")
            Picker("", selection: Binding(get: { app.settings.tape.driver }, set: { app.settings.tape.driver = $0; tape.driverChanged() })) {
                Text("LTFS (real drive)").tag("ltfs")
                Text("Simulated library").tag("simulated")
            }
            .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12)
            row("Device") { TextField("0", text: $app.settings.tape.drive).textFieldStyle(.roundedBorder) }
            SectionLabel(title: "New tapes")
            row("Name") { TextField("ARCLTO8_", text: $app.settings.tape.newTapePrefix).textFieldStyle(.roundedBorder) }
            row("Generation") {
                Picker("", selection: $app.settings.tape.generation) { ForEach([6, 7, 8, 9, 10], id: \.self) { Text("LTO-\($0)").tag($0) } }.labelsHidden()
            }
            row("Digits") { Stepper(app.settings.tape.padDigits == 0 ? "as written" : "\(app.settings.tape.padDigits)", value: $app.settings.tape.padDigits, in: 0...5) }
            Text("Next new tape: \(tape.nextNewTapeName(0)). Usable capacity \(ByteCount.format(LTOGeneration.usable(app.settings.tape.generation))) (5 % kept for the LTFS index).")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 4).fixedSize(horizontal: false, vertical: true)
            SectionLabel(title: "Cockpit bridge", note: "optional")
            row("URL") { TextField("https://cockpit.local", text: $app.settings.tape.cockpitURL).textFieldStyle(.roundedBorder) }
            row("Token") {
                SecureField("kept in the keychain", text: $cockpitToken).textFieldStyle(.roundedBorder)
                    .onChange(of: cockpitToken) { v in Keychain.set(v, account: "cockpit-token") }
            }
            if let p = tape.cockpitProblem {
                Text(p).font(Theme.ui(10.5)).foregroundStyle(Theme.error).padding(.horizontal, 12).fixedSize(horizontal: false, vertical: true)
            }
            Text("AlphaReplica asks Cockpit for compositions and reports what it archived. Cockpit never writes on this Mac. See docs/bridge.md.")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 4).fixedSize(horizontal: false, vertical: true)
            SectionLabel(title: "Archive only from", note: app.settings.tape.archiveRoots.isEmpty ? "any folder" : "\(app.settings.tape.archiveRoots.count) folder\(app.settings.tape.archiveRoots.count == 1 ? "" : "s")")
            ForEach(app.settings.tape.archiveRoots, id: \.self) { r in
                HStack {
                    Text(r.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(Theme.mono(10.5)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { app.settings.tape.archiveRoots.removeAll { $0 == r } } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(Theme.t3)
                }
                .padding(.horizontal, 12).padding(.vertical, 2)
            }
            Button("Add folder…") {
                let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
                p.message = "Folders this Mac may archive from (e.g. the RAID volumes)."
                if p.runModal() == .OK {
                    for u in p.urls where !app.settings.tape.archiveRoots.contains(u.path) { app.settings.tape.archiveRoots.append(u.path) }
                }
            }
            .buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12).padding(.vertical, 3)
            Text(app.settings.tape.archiveRoots.isEmpty
                 ? "Empty: any folder can be archived, as before, so the Cockpit bridge keeps working unchanged. Add the volumes you archive from and a composition can no longer make this Mac read anything else."
                 : "A composition item or a dropped folder outside these folders is refused. Remove them all to archive from anywhere again.")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 2).fixedSize(horizontal: false, vertical: true)
            SectionLabel(title: "Catalogue export")
            Text(app.settings.tape.exportFolder.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
                .padding(.horizontal, 12).lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 16)
        }
        .font(Theme.ui(11.5))
    }

    func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack {
            Text(label).foregroundStyle(Theme.t2).frame(width: 80, alignment: .leading)
            content()
        }
        .padding(.horizontal, 12).padding(.vertical, 3)
    }
}


/// Firmware update with ITDT: every condition is shown and must be green before the button works.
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
                        scanning = true; target = nil; confirm = ""
                        Task.detached(priority: .userInitiated) {
                            let found = ITDTTool.scan(tool: tool)
                            await MainActor.run { scanned = found; scanning = false }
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
                    running = true
                    Task.detached(priority: .userInitiated) {
                        let r = ITDTTool.updateFirmware(tool: tool, device: dev, file: f) { line in
                            DispatchQueue.main.async { output.append(line) }
                        }
                        await MainActor.run { running = false; result = r.passed; tape.refreshMaintenance() }
                    }
                }
                .buttonStyle(ConsoleButtonStyle(primary: true)).disabled(!refusals.isEmpty || running || result != nil)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
