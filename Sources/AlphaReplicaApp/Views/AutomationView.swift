import SwiftUI
import ServiceManagement
import ReplicaKit

/// Watch rules, notifications and running in the background.
struct AutomationView: View {
    @EnvironmentObject var model: OffloadModel
    @State private var tab = 0
    @State private var editing: WatchRule?
    @State private var testResult = ""
    @State private var ntfyToken = Keychain.get("ntfy-token") ?? ""
    /// The webhook address is a secret (whoever has it can post): kept in the keychain.
    @State private var webhook = ""

    var body: some View {
        HStack(spacing: 1) {
            VStack(spacing: 0) {
                PaneHeader(tabs: ["Watch rules"], selected: $tab, note: "\(model.settings.rules.filter(\.enabled).count) active")
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("A rule copies on its own: plug in the shuttle, it lands verified on the RAID and the NAS, and you get a notification.")
                            .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(.horizontal, 14).padding(.top, 14)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(model.settings.rules) { r in RuleRow(rule: r) { editing = r } }
                        HStack(spacing: 8) {
                            Button("New drive rule…") {
                                editing = WatchRule(name: "Shuttle drives", trigger: .volumeName("NAVETTE*"),
                                                    destinationIDs: model.settings.destinations.filter { $0.kind != .shuttle }.map(\.id))
                            }
                            Button("New card rule…") {
                                editing = WatchRule(name: "Every card", trigger: .anyCard,
                                                    destinationIDs: model.settings.destinations.filter(\.receivesEveryCard).map(\.id))
                            }
                            Button("New folder rule…") {
                                editing = WatchRule(name: "Exports", trigger: .folder(path: NSHomeDirectory() + "/Desktop", settleSeconds: 30),
                                                    destinationIDs: [])
                            }
                        }
                        .buttonStyle(ConsoleButtonStyle(small: true))
                        .padding(14)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .background(Theme.b2)

            VStack(spacing: 0) {
                PaneHeader(tabs: ["Notifications"], selected: .constant(0))
                ScrollView {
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
                                .onChange(of: ntfyToken) { v in Keychain.set(v, account: "ntfy-token") }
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
                        SectionLabel(title: "Send when")
                        Toggle("A card or drive is sealed", isOn: $model.settings.notifications.onSealed).toggleStyle(.checkbox).padding(.horizontal, 12)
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

                        SectionLabel(title: "In the background")
                        Toggle("Keep watching from the menu bar when the window is closed", isOn: $model.settings.keepRunningInMenuBar)
                            .toggleStyle(.checkbox).padding(.horizontal, 12)
                        Toggle("Open at login", isOn: Binding(get: { SMAppService.mainApp.status == .enabled }, set: { on in
                            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                            catch { model.lastError = "Open at login needs the bundled app (scripts/make-app.sh): \(error.localizedDescription)" }
                        }))
                        .toggleStyle(.checkbox).padding(.horizontal, 12).padding(.top, 3)
                        Spacer(minLength: 20)
                    }
                    .font(Theme.ui(11.5))
                }
            }
            .frame(width: 380)
            .background(Theme.b2)
        }
        .background(Theme.line)
        .sheet(item: $editing) { r in RuleEditor(rule: r).environmentObject(model) }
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

struct RuleRow: View {
    @EnvironmentObject var model: OffloadModel
    let rule: WatchRule
    let edit: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(get: { rule.enabled }, set: { v in var r = rule; r.enabled = v; model.saveRule(r) }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden()
            VStack(alignment: .leading, spacing: 4) {
                Text(rule.name).font(Theme.ui(12.5, .semibold))
                Text(rule.summary).font(Theme.ui(11)).foregroundStyle(Theme.t2)
                HStack(spacing: 4) {
                    Text("→").foregroundStyle(Theme.t3)
                    ForEach(rule.destinationIDs, id: \.self) { id in
                        if let d = model.destination(id) {
                            HStack(spacing: 4) { RoundedRectangle(cornerRadius: 2).fill(d.kind.color).frame(width: 7, height: 7); Text(d.name) }
                                .font(Theme.ui(10.5)).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(d.kind.color.opacity(0.14)))
                        }
                    }
                    if rule.destinationIDs.isEmpty { Text("no destination yet").font(Theme.ui(10.5)).foregroundStyle(Theme.warn) }
                }
                Text([rule.incremental ? "incremental" : "full copy", rule.ejectWhenSealed ? "ejects when sealed" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(Theme.mono(10)).foregroundStyle(Theme.t3)
            }
            Spacer()
            Button("Edit", action: edit).buttonStyle(ConsoleButtonStyle(small: true))
        }
        .padding(12)
        .raised()
        .opacity(rule.enabled ? 1 : 0.55)
        .padding(.horizontal, 12).padding(.top, 10)
    }
}

struct RuleEditor: View {
    @EnvironmentObject var model: OffloadModel
    @Environment(\.dismiss) private var dismiss
    @State var rule: WatchRule

    enum Kind: String, CaseIterable { case drive = "Drive name", card = "Any card", folder = "Folder" }

    var kind: Binding<Kind> {
        Binding(get: {
            switch rule.trigger { case .volumeName: .drive; case .anyCard: .card; case .folder: .folder }
        }, set: { k in
            switch k {
            case .drive: rule.trigger = .volumeName("NAVETTE*"); rule.incremental = true
            case .card: rule.trigger = .anyCard; rule.incremental = false
            case .folder: rule.trigger = .folder(path: NSHomeDirectory() + "/Desktop", settleSeconds: 30); rule.incremental = true
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.settings.rules.contains(where: { $0.id == rule.id }) ? "Edit rule" : "New rule").font(Theme.ui(15, .semibold))
            Form {
                TextField("Name", text: $rule.name)
                Picker("When", selection: kind) { ForEach(Kind.allCases, id: \.self) { Text($0.rawValue) } }
                switch rule.trigger {
                case .volumeName(let p):
                    TextField("Drive name", text: Binding(get: { p }, set: { rule.trigger = .volumeName($0) }), prompt: Text("NAVETTE*"))
                    Text("* matches anything, ? one character. Case does not matter. Matching drives: \(matching(p))")
                        .font(.caption).foregroundStyle(.secondary)
                case .anyCard:
                    Text("Every camera or sound card AlphaReplica recognises is offloaded as soon as it is inserted.").font(.caption).foregroundStyle(.secondary)
                case .folder(let path, let secs):
                    HStack {
                        Text(path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") {
                            let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                            if p.runModal() == .OK, let u = p.url { rule.trigger = .folder(path: u.path, settleSeconds: secs) }
                        }
                    }
                    Stepper("Copy after \(secs) s without change", value: Binding(get: { secs }, set: { rule.trigger = .folder(path: path, settleSeconds: $0) }), in: 5...600, step: 5)
                }
                Section("Copy to") {
                    ForEach(model.settings.destinations) { d in
                        Toggle(isOn: Binding(get: { rule.destinationIDs.contains(d.id) }, set: { on in
                            if on { rule.destinationIDs.append(d.id) } else { rule.destinationIDs.removeAll { $0 == d.id } }
                        })) { HStack { RoundedRectangle(cornerRadius: 2).fill(d.kind.color).frame(width: 8, height: 8); Text(d.name) } }
                    }
                    if model.settings.destinations.isEmpty { Text("Add a destination first (Offload or Copy › Destinations).").foregroundStyle(.secondary) }
                }
                Toggle("Only copy what is not sealed yet (incremental)", isOn: $rule.incremental)
                if rule.folderPath == nil { Toggle("Eject once sealed", isOn: $rule.ejectWhenSealed) }
            }
            .formStyle(.grouped)
            HStack {
                if model.settings.rules.contains(where: { $0.id == rule.id }) {
                    Button("Delete rule", role: .destructive) { model.deleteRule(rule); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { model.saveRule(rule); dismiss() }.keyboardShortcut(.defaultAction)
                    .disabled(rule.name.trimmingCharacters(in: .whitespaces).isEmpty || rule.destinationIDs.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    func matching(_ pattern: String) -> String {
        let names = model.volumes.map(\.name).filter { fnmatch(pattern, $0, FNM_CASEFOLD) == 0 }
        return names.isEmpty ? "none plugged in now" : names.joined(separator: ", ")
    }
}
