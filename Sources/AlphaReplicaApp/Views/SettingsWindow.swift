import SwiftUI
import AppKit
import ServiceManagement
import ReplicaEngine
import ReplicaKit
import ReplicaTape

// MARK: - AlphaReplica › Settings… (⌘,)
//
// What belongs to this Mac and its operator, not to a shoot: who signs COPY and TAPE, notifications,
// running in the background, cloud accounts, the tools that read clips, the LTO drive, updates.
// The dividing line: nothing here changes how a project's cards are copied, named or checked. That is
// the project's, in OFFLOAD's right-hand pane, so reopening a shoot never gives different folders or
// checksums because a preference moved in between. COPY's own checks stay in COPY's pane.

enum SettingsTab: String, CaseIterable {
    case general, notifications, cloud, media, tape, updates

    var title: String {
        switch self {
        case .general: "General"; case .notifications: "Notifications"; case .cloud: "Cloud"
        case .media: "Media Tools"; case .tape: "Tape"; case .updates: "Updates"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"; case .notifications: "bell.badge"; case .cloud: "icloud"
        case .media: "film.stack"; case .tape: "externaldrive"; case .updates: "arrow.down.circle"
        }
    }
    /// The tab the Settings window shows; a button elsewhere sets it before opening the window.
    static let storageKey = "settingsTab"
}

struct AppSettingsView: View {
    @AppStorage(SettingsTab.storageKey) private var tab = SettingsTab.general.rawValue

    var body: some View {
        TabView(selection: $tab) {
            ForEach(SettingsTab.allCases, id: \.self) { t in
                SettingsPage(tab: t)
                    .tabItem { Label(t.title, systemImage: t.symbol) }
                    .tag(t.rawValue)
            }
        }
        .frame(width: 560, height: 560)
        .preferredColorScheme(.dark)
    }
}

/// One tab's content, in the console style of the panes (also rendered alone by `--snapshot-settings`).
struct SettingsPage: View {
    let tab: SettingsTab

    var body: some View {
        ScrollView {
            Group {
                switch tab {
                case .general: GeneralSettings()
                case .notifications: NotificationSettingsView()
                case .cloud: CloudSettings()
                case .media: MediaToolsSettings()
                case .tape: TapeSettingsView()
                case .updates: UpdateSettingsView()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 16)
        }
        .background(Theme.b2)
        .foregroundStyle(Theme.t1)
        .font(Theme.ui(11.5))
    }
}

/// A button that opens Settings on one tab.
struct SettingsButton: View {
    let title: String
    let tab: SettingsTab
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button(title) {
            UserDefaults.standard.set(tab.rawValue, forKey: SettingsTab.storageKey)
            openSettings()
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// MARK: General

struct GeneralSettings: View {
    @EnvironmentObject var model: OffloadModel
    @State private var cockpitToken = Keychain.get(CockpitCopies.keychainAccount) ?? ""
    @State private var showCockpit = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Operator", note: "COPY and TAPE")
            ConsoleField(text: $model.settings.preferences.operatorName, prompt: "Name")
            note("Signs the MHLs and certificates of COPY and TAPE. In OFFLOAD the project's DIT signs (project settings).")

            SectionLabel(title: "Projects", note: ".\(ProjectFile.fileExtension)")
            note("One file per project, named after it. Double-click one, or open it with File › Open Project…: a project from another Mac is added to yours with its destinations.")
            HStack(spacing: 8) {
                Button("Show Projects in Finder") {
                    guard let f = model.settingsFolder else { return }
                    let dir = AppSettings.projectsFolder(in: f)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                }
            }
            .buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12).padding(.top, 6)

            SectionLabel(title: "Reports")
            Text(model.reportsFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                .font(Theme.mono(10.5)).foregroundStyle(Theme.t2).padding(.horizontal, 12).lineLimit(1).truncationMode(.middle)
            note("Next certificate number: \(String(format: "%04d", model.settings.nextReportNumber)).")
            Button("Show Reports Folder") { NSWorkspace.shared.open(model.reportsFolder) }
                .buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12).padding(.top, 6)

            SectionLabel(title: "Copies at the same time", note: "OFFLOAD and COPY")
            Picker("", selection: $model.settings.copiesAtOnce) {
                Text("Automatic — measured before each batch").tag(0)
                Text("One after the other").tag(1)
                ForEach(2...8, id: \.self) { Text("\($0)").tag($0) }
            }
            .labelsHidden().pickerStyle(.menu).frame(maxWidth: 300).padding(.horizontal, 12)
            note(model.settings.copiesAtOnce == 0
                 ? "Before a batch, AlphaReplica reads each source for 2 s and writes to each destination for a few seconds, with one copy then four (hidden scratch files, removed at once), then runs as many copies as the destinations take: never two from one drive, and one at a time on a destination that is slower with two."
                 : "Never two copies from one source drive.")

            SectionLabel(title: "In the background")
            Toggle("Keep watching from the menu bar when the window is closed", isOn: $model.settings.keepRunningInMenuBar)
                .toggleStyle(.checkbox).padding(.horizontal, 12)
            Toggle("Open at login", isOn: Binding(get: { SMAppService.mainApp.status == .enabled }, set: { on in
                do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                catch { model.lastError = "Open at login needs the bundled app (scripts/make-app.sh): \(error.localizedDescription)" }
            }))
            .toggleStyle(.checkbox).padding(.horizontal, 12).padding(.top, 3)
            note("Watch rules keep copying while the window is closed.")

            // Cobalt's planner: one line until an address is set.
            if showCockpit || !model.settings.preferences.cockpitCopiesURL.isEmpty {
                SectionLabel(title: "Copies from Cockpit", note: "COPY, optional")
                ConsoleField(text: $model.settings.preferences.cockpitCopiesURL, prompt: "https://cockpit.local")
                    .onChange(of: model.settings.preferences.cockpitCopiesURL) { _, _ in model.cockpitCopies.settingsChanged() }
                SecureField("Token, kept in the keychain", text: $cockpitToken).textFieldStyle(.roundedBorder).padding(.horizontal, 12).padding(.top, 6)
                    .onChange(of: cockpitToken) { _, v in Keychain.set(v, account: CockpitCopies.keychainAccount); model.cockpitCopies.settingsChanged() }
                if let p = SecureURL.problem(model.settings.preferences.cockpitCopiesURL) {
                    Text(p).font(Theme.ui(10.5)).foregroundStyle(Theme.error).padding(.horizontal, 12).padding(.top, 4).fixedSize(horizontal: false, vertical: true)
                }
                note("The disks prepared in Cockpit appear in COPY. AlphaReplica asks for them and says what was copied; Cockpit never writes on this Mac.")
            } else {
                Button("Receive copies from a Cockpit server…") { showCockpit = true }
                    .buttonStyle(.link).font(Theme.ui(10.5)).padding(.horizontal, 12).padding(.top, 14)
            }
        }
    }

    func note(_ text: String) -> some View {
        Text(text).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 4)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A text field in the panes' console style.
struct ConsoleField: View {
    @Binding var text: String
    var prompt = ""
    var mono = false

    var body: some View {
        TextField("", text: $text, prompt: Text(prompt))
            .textFieldStyle(.plain).font(mono ? Theme.mono(11) : Theme.ui(11.5))
            .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x121212)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2A2A2A))))
            .padding(.horizontal, 12)
    }
}

// MARK: Notifications

struct NotificationSettingsView: View {
    @EnvironmentObject var model: OffloadModel
    @State private var testResult = ""
    @State private var ntfyToken = Keychain.get("ntfy-token") ?? ""
    /// The webhook address is a secret (whoever has it can post): kept in the keychain.
    @State private var webhook = ""
    @State private var mailPassword = Keychain.get(Mailer.account) ?? ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "ntfy", note: "phone push, self-hostable")
            field("Server", text: $model.settings.notifications.ntfyServer, prompt: "https://ntfy.sh")
            if let why = SecureURL.problem(model.settings.notifications.ntfyServer, defaultScheme: "https") { problem(why) }
            field("Topic", text: $model.settings.notifications.ntfyTopic, prompt: "cobalt-dit")
            HStack {
                Text("Token").font(Theme.ui(11.5)).foregroundStyle(Theme.t2).frame(width: 70, alignment: .leading)
                SecureField("optional, kept in the keychain", text: $ntfyToken)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Keychain.set(ntfyToken, account: "ntfy-token") }
                    .onChange(of: ntfyToken) { _, v in Keychain.set(v, account: "ntfy-token") }
            }
            .padding(.horizontal, 12).padding(.vertical, 3)
            SectionLabel(title: "Webhook", note: "Slack, Mattermost…")
            HStack {
                Text("URL").font(Theme.ui(11.5)).foregroundStyle(Theme.t2).frame(width: 70, alignment: .leading)
                // Shows the address in use (keychain, or settings.json from an earlier version). Every edit
                // goes to the keychain and empties settings.json; clearing the field removes it everywhere.
                SecureField("https://hooks.slack.com/…, kept in the keychain", text: Binding(get: { webhook }, set: { v in
                    webhook = v
                    model.settings.notifications.storeWebhook(v, store: { Keychain.set($0, account: Notifier.webhookAccount) },
                                                              read: { Keychain.get(Notifier.webhookAccount) })
                }))
                .textFieldStyle(.roundedBorder)
                .onAppear { webhook = Notifier.webhookURL(model.settings.notifications) }
            }
            .padding(.horizontal, 12).padding(.vertical, 3)
            if !model.settings.notifications.webhookURL.isEmpty {
                Text("Saved by an earlier version in settings.json and still used. Edit it here to move it to the keychain; clear it to switch the webhook off.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.warn).padding(.horizontal, 12).fixedSize(horizontal: false, vertical: true)
            }
            if let why = SecureURL.problem(Notifier.webhookURL(model.settings.notifications)) { problem(why) }
            SectionLabel(title: "E-mail", note: "your own SMTP server")
            field("Server", text: $model.settings.notifications.mailServer, prompt: "mail.example.com, or mail.example.com:587")
            field("User", text: $model.settings.notifications.mailUser, prompt: "often the address itself")
            HStack {
                Text("Password").font(Theme.ui(11.5)).foregroundStyle(Theme.t2).frame(width: 70, alignment: .leading)
                SecureField("kept in the keychain", text: $mailPassword).textFieldStyle(.roundedBorder)
                    .onChange(of: mailPassword) { _, v in Keychain.set(v, account: Mailer.account) }
            }
            .padding(.horizontal, 12).padding(.vertical, 3)
            field("From", text: $model.settings.notifications.mailFrom, prompt: "replica@example.com")
            field("To", text: $model.settings.notifications.mailTo, prompt: "you@example.com")
            if let why = Mailer.problem(model.settings.notifications) { problem(why) }
            SectionLabel(title: "Send when")
            Toggle("A card or drive is sealed, or a sync is done", isOn: $model.settings.notifications.onSealed).toggleStyle(.checkbox).padding(.horizontal, 12)
            Toggle("Something fails or stops", isOn: $model.settings.notifications.onFailure).toggleStyle(.checkbox).padding(.horizontal, 12).padding(.top, 3)
            HStack {
                Button("Send a test") {
                    testResult = "Sending…"
                    let s = model.settings.notifications
                    Task { testResult = await Notifier.test(s) }
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
                Text(testResult).font(Theme.ui(11)).foregroundStyle(Theme.t2).lineLimit(2)
            }
            .padding(12)
        }
    }

    func problem(_ text: String) -> some View {
        Text(text).font(Theme.ui(10.5)).foregroundStyle(Theme.error).padding(.horizontal, 12).fixedSize(horizontal: false, vertical: true)
    }

    func field(_ label: String, text: Binding<String>, prompt: String) -> some View {
        HStack {
            Text(label).font(Theme.ui(11.5)).foregroundStyle(Theme.t2).frame(width: 70, alignment: .leading)
            TextField("", text: text, prompt: Text(prompt)).textFieldStyle(.roundedBorder)
        }
        .padding(.horizontal, 12).padding(.vertical, 3)
    }
}

// MARK: Media tools

struct MediaToolsSettings: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Clip readers", note: "picture reports")
            Text("What reads clips on this Mac for picture reports: stills, timecode, camera settings. A project chooses whether it makes picture reports.")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).fixedSize(horizontal: false, vertical: true)
            ReadersList().padding(.horizontal, 12).padding(.top, 4)
        }
    }
}

// MARK: Tape

struct TapeSettingsView: View {
    @EnvironmentObject var app: OffloadModel
    @EnvironmentObject var tape: TapeModel
    @State private var cockpitToken = Keychain.get("cockpit-token") ?? ""
    @State private var showCockpit = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Drive")
            Picker("", selection: Binding(get: { app.settings.tape.driver }, set: { app.settings.tape.driver = $0; tape.driverChanged() })) {
                Text("LTFS (real drive)").tag("ltfs")
                Text("Simulated library").tag("simulated")
            }
            .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12)
            row("First drive") { TextField("0", text: $app.settings.tape.drive).textFieldStyle(.roundedBorder) }
                .help("The drive One drive writes with, and the one proposed first in Spread and Duplicate (TAPE › Drives: click a card)")
            if tape.isSimulated {
                row("Drives") {
                    Stepper("\(app.settings.tape.simulatedDrives) simulated drive\(app.settings.tape.simulatedDrives == 1 ? "" : "s")",
                            value: Binding(get: { app.settings.tape.simulatedDrives }, set: { app.settings.tape.simulatedDrives = $0; tape.driverChanged() }), in: 1...4)
                }
                .disabled(tape.busy != nil)
            }
            Toggle("Keep the Mac at full speed while writing", isOn: $app.settings.tape.fullSpeed)
                .font(Theme.ui(11.5)).padding(.horizontal, 12).padding(.top, 6)
                .disabled(!FullSpeedHold.isSupported)
            Text("An Apple-silicon Mac slows the path to a Thunderbolt SAS adapter while its GPU is idle: measured on a Mac mini M2 with LTO-8, 164 MB/s written without this, 258 MB/s with it. A tiny GPU task runs while a tape is written (about a fifth of one processor core).")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 2).fixedSize(horizontal: false, vertical: true)
            SectionLabel(title: "New tapes")
            row("Name") { TextField("ARCLTO8_", text: $app.settings.tape.newTapePrefix).textFieldStyle(.roundedBorder) }
            row("Generation") {
                Picker("", selection: $app.settings.tape.generation) { ForEach([6, 7, 8, 9, 10], id: \.self) { Text("LTO-\($0)").tag($0) } }.labelsHidden()
            }
            row("Digits") { Stepper(app.settings.tape.padDigits == 0 ? "as written" : "\(app.settings.tape.padDigits)", value: $app.settings.tape.padDigits, in: 0...5) }
            Text("Next new tape: \(tape.nextNewTapeName(0)). Usable capacity \(ByteCount.format(LTOGeneration.usable(app.settings.tape.generation))) (5 % kept for the LTFS index).")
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
                 ? "Empty: any folder can be archived. Add the volumes you archive from and nothing else can be read for a tape, not even when a planner (Cockpit) asks for it."
                 : "A composition item or a dropped folder outside these folders is refused. Remove them all to archive from anywhere again.")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 2).fixedSize(horizontal: false, vertical: true)
            SectionLabel(title: "Catalogue", note: "\(tape.tapes.count) tape\(tape.tapes.count == 1 ? "" : "s")")
            Text("Export").font(Theme.ui(11.5)).foregroundStyle(Theme.t2).padding(.horizontal, 12).padding(.top, 2)
            Text(tape.exportFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(Theme.mono(10.5)).foregroundStyle(Theme.t2)
                .padding(.horizontal, 12).lineLimit(2).truncationMode(.middle)
            if tape.isSimulated {
                Text("The simulated library has its own catalogue and export, inside the library: simulated tapes never reach the real ones.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Export now") { tape.export() }
                    .help("Write tapes.json and tapes/<TAPE>.jsonl for Cockpit and other tools (also done after every session)")
                Button("Show in Finder") {
                    let u = tape.exportFolder
                    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(u)
                }
            }
            .buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12).padding(.top, 6)
            Button("Import Canister's catalogues…") {
                let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                p.message = "Choose Canister's data folder (it contains Catalogs and Media Hash Lists)."
                if p.runModal() == .OK, let u = p.url { tape.importCanister(u) }
            }
            .buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12).padding(.top, 10)
            .disabled(tape.busy != nil)
            if let b = tape.busy {
                Text(b).font(Theme.ui(10.5)).foregroundStyle(Theme.t2).padding(.horizontal, 12).padding(.top, 2)
            }
            Text("Reads Canister's Catalogs and Media Hash Lists, so tapes Canister wrote can be searched here. Sizes and hashes AlphaReplica recorded are kept; a tape AlphaReplica formatted since is skipped. Also: replica catalog import-canister.")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 2).fixedSize(horizontal: false, vertical: true)
            if tape.cockpit != nil {
                HStack(spacing: 8) {
                    if tape.cockpitImportStop != nil {
                        Button("Stop the import") { tape.stopCockpitImport() }
                    } else {
                        Button("Import Cockpit's catalogue") { tape.importCockpitCatalogue() }.disabled(tape.importing != nil)
                    }
                }
                .buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12).padding(.top, 10)
                Text("Cockpit's LTO tapes and their hashes, so a tape AlphaReplica never wrote can be restored from Find & restore. Only the tapes whose catalogue changed are read again. Also: replica catalog import-cockpit.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 2).fixedSize(horizontal: false, vertical: true)
            }
            // Cockpit is Cobalt's planner: folded away until an address is set, so nobody else is bothered by it.
            if showCockpit || !app.settings.tape.cockpitURL.isEmpty {
                SectionLabel(title: "Cockpit", note: "Cobalt's planner, optional")
                row("URL") {
                    TextField("https://cockpit.local", text: $app.settings.tape.cockpitURL).textFieldStyle(.roundedBorder)
                        .onChange(of: app.settings.tape.cockpitURL) { _, _ in tape.cockpitSettingsChanged() }
                }
                row("Token") {
                    SecureField("kept in the keychain", text: $cockpitToken).textFieldStyle(.roundedBorder)
                        .onChange(of: cockpitToken) { _, v in Keychain.set(v, account: "cockpit-token"); tape.cockpitSettingsChanged() }
                }
                if let p = tape.cockpitProblem {
                    Text(p).font(Theme.ui(10.5)).foregroundStyle(Theme.error).padding(.horizontal, 12).fixedSize(horizontal: false, vertical: true)
                }
                Text("AlphaReplica asks Cockpit for compositions and reports what it archived. Cockpit never writes on this Mac. See docs/bridge.md.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 4).fixedSize(horizontal: false, vertical: true)
            } else {
                Button("Connect to a Cockpit server…") { showCockpit = true }
                    .buttonStyle(.link).font(Theme.ui(10.5)).padding(.horizontal, 12).padding(.top, 14)
            }
            SectionLabel(title: "Maintenance", note: "drives, firmware, macFUSE, LTFS")
            TapeMaintenanceView()
        }
    }

    func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack {
            Text(label).foregroundStyle(Theme.t2).frame(width: 80, alignment: .leading)
            content()
        }
        .padding(.horizontal, 12).padding(.vertical, 3)
    }
}
