import SwiftUI
import AppKit
import ReplicaEngine
import ReplicaHash
import ReplicaKit

enum Workspace: String, CaseIterable {
    case offload = "Offload", copy = "Copy", tape = "Tape", history = "History", automation = "Automation"
    var mode: SourceMode? { self == .offload ? .offload : self == .copy ? .copy : nil }
}

struct RootView: View {
    @EnvironmentObject var model: OffloadModel
    @State private var workspace: Workspace
    init(workspace: Workspace = .offload) { _workspace = State(initialValue: workspace) }

    var body: some View {
        VStack(spacing: 0) {
            TopBar(workspace: $workspace)
            Group {
                switch workspace {
                case .offload: TransferWorkspace(mode: .offload)
                case .copy: TransferWorkspace(mode: .copy)
                case .tape: TapeWorkspace()
                case .history: HistoryView()
                case .automation: AutomationView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            StatusBar()
        }
        .background(Theme.b1)
        .foregroundStyle(Theme.t1)
        .font(Theme.ui(12))
        .preferredColorScheme(.dark)
        .alert("Eject \(model.ejectWarning?.label ?? "")?", isPresented: Binding(get: { model.ejectWarning != nil }, set: { if !$0 { model.ejectWarning = nil } })) {
            Button("Keep the card", role: .cancel) { model.ejectWarning = nil }
            Button("Eject unsealed card", role: .destructive) {
                if let s = model.ejectWarning { model.eject(s, force: true) }
                model.ejectWarning = nil
            }
        } message: {
            Text("This card is not sealed on every destination it is linked to. Ejecting is safe for the card, but do not format it until it is sealed.")
        }
        .alert("AlphaReplica", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("OK") { model.lastError = nil }
        } message: { Text(model.lastError ?? "") }
    }
}

struct TopBar: View {
    @EnvironmentObject var model: OffloadModel
    @Binding var workspace: Workspace

    var body: some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: 64)   // traffic lights
            // Only OFFLOAD has a project; COPY shows its own checks; TAPE, HISTORY, AUTOMATION nothing.
            if workspace == .offload {
                ProjectMenu()
                ShootDayButton()
            }
            if let mode = workspace.mode {
                let p = model.settings.preset(for: mode)
                Chip(text: p.algorithms.map(\.name).joined(separator: " · "))
                if p.verification == .readBack { Chip(text: "ASC MHL v2") } else { Chip(text: "SIZE ONLY") }
            }
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                ForEach(Workspace.allCases, id: \.self) { w in
                    Button { workspace = w } label: {
                        Text(w.rawValue.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.95)
                            .foregroundStyle(workspace == w ? Theme.t1 : Theme.t3)
                            .padding(.horizontal, 14).frame(height: 44)
                            .overlay(alignment: .bottom) {
                                if workspace == w { RoundedRectangle(cornerRadius: 1).fill(Theme.accent).frame(height: 2).padding(.horizontal, 10) }
                            }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            Spacer(minLength: 8)
            StatusStrip(destinations: workspace == .offload ? model.settings.destinations(for: .offload) : model.settings.destinations)
            if model.isRunning {
                Button("Stop") { model.stop() }.buttonStyle(ConsoleButtonStyle())
            }
            if let mode = workspace.mode {
            let n = model.pendingSources(mode).count
            Button {
                model.startPending(mode)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill").font(.system(size: 9))
                    Text(n == 0 ? "Start" : n == 1 ? "Start 1 transfer" : "Start \(n) transfers")
                }
            }
            .buttonStyle(ConsoleButtonStyle(primary: true))
            .disabled(n == 0)
            .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(LinearGradient(colors: [Theme.rgb(0x252525), Theme.rgb(0x1D1D1D)], startPoint: .top, endPoint: .bottom))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

/// The shoot day in the top bar. The operator moves it on by hand every shoot day, so one click
/// does it: click for the next day, Shift-click for the previous one (a click too many).
/// Cards already copying keep the day they started with.
struct ShootDayButton: View {
    @EnvironmentObject var model: OffloadModel
    @State private var hover = false

    var body: some View {
        let day = model.settings.project.shootDay
        let next = ProjectInfo.shootDay(day, adding: 1), previous = ProjectInfo.shootDay(day, adding: -1)
        Button {
            let back = NSEvent.modifierFlags.contains(.shift)
            model.settings.project.shootDay = back ? previous : next
        } label: {
            Chip(text: day.isEmpty ? "DAY –" : day, accent: true)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.accent.opacity(hover ? 0.6 : 0), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Shoot day. Click: \(next). Shift-click: \(previous).")
        .accessibilityLabel("Shoot day \(day)")
        .accessibilityHint("Moves to \(next); with Shift, back to \(previous).")
    }
}

/// LEDs: one per destination (online / missing), then today's sealed count.
struct StatusStrip: View {
    @EnvironmentObject var model: OffloadModel
    /// OFFLOAD: the open project's; elsewhere every destination.
    let destinations: [DestinationConfig]
    var body: some View {
        HStack(spacing: 10) {
            if destinations.isEmpty {
                LED(label: "No destination", color: Theme.warn)
            }
            ForEach(destinations.prefix(5)) { d in
                LED(label: d.kind.short, color: model.isOnline(d) ? Theme.ok : Theme.warn)
                    .help(model.isOnline(d) ? "\(d.name) is online" : "\(d.name) is not mounted")
            }
            Rectangle().fill(Theme.rgb(0x2E2E2E)).frame(width: 1, height: 14)
            Text("\(model.sealedToday) SEALED").font(.system(size: 10.5, weight: .semibold)).tracking(0.5)
                .foregroundStyle(model.sealedToday > 0 ? Theme.ok : Theme.t3)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x141414)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2E2E2E))))
    }
}

struct StatusBar: View {
    @EnvironmentObject var model: OffloadModel
    var body: some View {
        HStack(spacing: 16) {
            Text("\(Text("\(model.sources.count)").foregroundColor(Theme.t2)) sources · \(Text("\(model.settings.destinations.count)").foregroundColor(Theme.t2)) destinations")
            if model.bytesInFlight > 0 {
                Text("\(Text(ByteCount.format(model.bytesInFlight)).foregroundColor(Theme.t2)) in flight")
            }
            if let j = model.jobs.first(where: { $0.state == .running }), let r = j.rate(lane: 0) {
                Text("\(j.label) · \(j.phase == .verifying ? "reading back" : "copying") \(Text(ByteCount.format(UInt64(r)) + "/s").foregroundColor(Theme.t2))")
            }
            Spacer()
            Text("Reports → \(AppSettings.reportsFolder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
                .onTapGesture { NSWorkspace.shared.open(AppSettings.reportsFolder) }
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

/// The project OFFLOAD works for: switch, edit, start a new one.
struct ProjectMenu: View {
    @EnvironmentObject var model: OffloadModel
    @State private var editing = false
    @State private var creating = false

    var body: some View {
        Menu {
            let current = model.settings.currentProject.id
            ForEach(model.projectList()) { p in
                Button { model.openProject(p.id) } label: {
                    Text((p.id == current ? "✓ " : "") + p.name + (p.shootDay.isEmpty ? "" : "  ·  \(p.shootDay)"))
                }
                .disabled(p.id != current && !model.canSwitchProject)
            }
            Divider()
            Button("Edit \(model.settings.project.name)…") { editing = true }
            Button("New project…") { creating = true }.disabled(!model.canSwitchProject)
            Divider()
            Button("Show projects in Finder") { model.showProjectsFolder() }
        } label: {
            Text(model.settings.project.name).font(Theme.ui(13, .semibold))
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(model.canSwitchProject ? "Project: switch, edit, new" : "Cards are being copied for this project: another one can be opened once they are done")
        .popover(isPresented: $editing, arrowEdge: .bottom) { ProjectEditor().environmentObject(model) }
        .sheet(isPresented: $creating) { NewProjectSheet().environmentObject(model) }
    }
}

struct NewProjectSheet: View {
    @EnvironmentObject var model: OffloadModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var likeCurrent = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New project").font(Theme.ui(15, .semibold))
            Text("A project holds what OFFLOAD needs for a shoot: shoot day, DIT, card numbering, folder template, checksums and the destinations its cards go to. COPY and TAPE do not use one.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Name", text: $name, prompt: Text("FEATURE_2027"))
                Toggle("Same folder template, checksums and destinations as \(model.settings.project.name)", isOn: $likeCurrent)
            }
            .formStyle(.grouped)
            Text(likeCurrent ? "It starts at DAY01, card 1. Change anything in it afterwards: \(model.settings.project.name) stays as it is."
                             : "It starts at DAY01, card 1, with the default template and checksums and no destination.")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { model.newProject(name: name, likeCurrent: likeCurrent); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

struct ProjectEditor: View {
    @EnvironmentObject var model: OffloadModel
    var body: some View {
        Form {
            TextField("Project", text: $model.settings.project.name)
            TextField("Shoot day", text: $model.settings.project.shootDay)
            TextField("Operator (DIT)", text: $model.settings.project.operatorName)
            TextField("Camera letter for unnamed cards", text: $model.settings.project.cameraLetter)
            Stepper("Next card number: \(model.settings.project.nextCounter)", value: $model.settings.project.nextCounter, in: 1...999)
            Stepper("New shoot day starts at \(model.settings.preset.dayRolloverHour):00", value: $model.settings.preset.dayRolloverHour, in: 0...12)
        }
        .formStyle(.grouped)
        .frame(width: 340)
        .padding(4)
    }
}
