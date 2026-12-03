import SwiftUI
import ReplicaKit

/// Watch rules. Notifications and running in the background are in Settings (⌘,).
struct AutomationView: View {
    @EnvironmentObject var model: OffloadModel
    @State private var tab = 0
    @State private var editing: WatchRule?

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
                        HStack(spacing: 8) {
                            Text(notificationSummary).font(Theme.ui(11)).foregroundStyle(Theme.t3)
                            SettingsButton(title: "Notifications…", tab: .notifications).buttonStyle(ConsoleButtonStyle(small: true))
                            SettingsButton(title: "In the background…", tab: .general).buttonStyle(ConsoleButtonStyle(small: true))
                        }
                        .padding(.horizontal, 14)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .background(Theme.b2)
        }
        .background(Theme.line)
        .sheet(item: $editing) { r in RuleEditor(rule: r).environmentObject(model) }
    }

    /// Where a rule's notifications go, in a few words.
    var notificationSummary: String {
        let n = model.settings.notifications
        let phone = n.ntfyTopic.isEmpty ? "" : ", ntfy “\(n.ntfyTopic)”"
        let bg = model.settings.keepRunningInMenuBar ? "rules keep running from the menu bar" : "rules stop when the window closes"
        return "Notifications on this Mac\(phone) · \(bg)."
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
