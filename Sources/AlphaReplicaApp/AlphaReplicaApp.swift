import SwiftUI
import AppKit
import ReplicaUpdate
import ReplicaTape

struct AlphaReplicaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model: OffloadModel
    @StateObject private var tape: TapeModel
    @StateObject private var sync: SyncModel
    @StateObject private var updater = UpdateManager(feed: .alphaReplica)
    @StateObject private var reportProblem = ReportProblem()

    init() {
        let m = OffloadModel()
        _model = StateObject(wrappedValue: m)
        let tape = TapeModel(app: m)
        tape.logFolder = LTFSDriver.logFolder
        _tape = StateObject(wrappedValue: tape)
        _sync = StateObject(wrappedValue: SyncModel(app: m))
    }

    /// Installing an update quits the app: never while anything is being copied, sent or written to tape.
    static func installBlocker(_ model: OffloadModel, _ tape: TapeModel, _ sync: SyncModel) -> String? {
        if let b = sync.busyText { return "A sync is at work (\(b)). Install the update once it is done (or stopped): installing quits AlphaReplica." }
        if model.jobs.contains(where: { $0.isActive }) {
            return "Copies are running or queued. Install the update once they are done (or stopped): installing quits AlphaReplica."
        }
        if model.cloudJobsActive || model.jobs.contains(where: { $0.cloud.contains { $0.state == .waiting } }) {
            return "Cloud uploads are running or waiting. Install the update once they are done (or stopped): installing quits AlphaReplica."
        }
        if let b = tape.busy { return "The tape drive is busy (\(b)). Install the update once it is done." }
        return nil
    }

    /// The automatic check: at launch, then every hour (it asks the feed at most every 6 hours), also
    /// while the window is closed and AlphaReplica keeps watching from the menu bar.
    private func startUpdates() {
        updater.channel = model.settings.updates.channel
        updater.installBlocker = { [weak model, weak tape, weak sync] in
            guard let model, let tape, let sync else { return nil }
            return Self.installBlocker(model, tape, sync)
        }
        guard delegate.updateTimer == nil else { return }
        let tick = { [weak model, weak updater] in
            guard let model, let updater, model.settings.updates.automatic else { return }
            updater.checkIfDue()
        }
        tick()
        delegate.updateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in Task { @MainActor in tick() } }
    }

    var body: some Scene {
        // One window, not a WindowGroup: a WindowGroup opens another window for every project file
        // double-clicked in Finder (AlphaSUB and AlphaDCP learnt it too). The file reaches the window
        // through onOpenURL; with the window closed (menu bar), SwiftUI opens it again first.
        Window("AlphaReplica", id: "main") {
            RootView()
                .environmentObject(model)
                .environmentObject(tape)
                .environmentObject(sync)
                .environmentObject(updater)
                .frame(minWidth: 1180, minHeight: 700)
                // Only files: no URL scheme is registered, and nothing else is opened.
                .onOpenURL { url in if url.isFileURL { model.openProjectFile(url) } }
                .onAppear {
                    model.startMonitoring()
                    sync.startSchedules()
                    delegate.sync = sync
                    delegate.keepRunning = { [weak model] in model?.settings.keepRunningInMenuBar ?? false }
                    startUpdates()
                }
                .onChange(of: model.settings.updates) { _, u in updater.channel = u.channel }
                .sheet(isPresented: $updater.showingSheet) { UpdateSheet(updater: updater) }
                .sheet(isPresented: $updater.showingReleaseNotes) { ReleaseNotesSheet(updater: updater) }
                .sheet(isPresented: $reportProblem.showing) { ReportProblemSheet(state: reportProblem) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 880)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.check(userInitiated: true) }
            }
            CommandGroup(replacing: .help) {
                ReleaseNotesCommand(updater: updater)
                ReportProblemCommand(state: reportProblem)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Project…") { model.showingNewProject = true }
                    .keyboardShortcut("n").disabled(!model.canSwitchProject)
                Button("Open Project…") { ProjectPanels.open(model) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Divider()
                Button("Add Source Folder…") {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
                    if p.runModal() == .OK { p.urls.forEach { model.addSourceFolder($0) } }
                }.keyboardShortcut("o")
                Button("Add Destination…") {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                    if p.runModal() == .OK, let u = p.url { model.addDestination(u) }
                }.keyboardShortcut("d", modifiers: [.command, .shift])
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button("Show Project in Finder") { model.showProjectInFinder() }
                Button("Export Project…") { ProjectPanels.export(model) }
                Divider()
                Button("Show Reports Folder") { NSWorkspace.shared.open(AppSettings.reportsFolder) }
            }
        }

        // AlphaReplica › Settings… (⌘,): this Mac and its operator. A project's settings are in OFFLOAD.
        Settings {
            AppSettingsView()
                .environmentObject(model)
                .environmentObject(tape)
                .environmentObject(updater)
        }

        MenuBarExtra {
            MenuBarContent().environmentObject(model).environmentObject(sync)
        } label: {
            Image(systemName: model.isRunning || sync.isBusy ? "arrow.triangle.2.circlepath" : "checkmark.shield")
        }
    }
}

/// What is running, what was sealed, and a way back to the window.
struct MenuBarContent: View {
    @EnvironmentObject var model: OffloadModel
    @EnvironmentObject var sync: SyncModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if let j = model.jobs.first(where: { $0.state == .running }) {
            let p = j.progress
            Text("\(j.label) · \(OffloadModel.phaseText(j.phase))")
            if let p, p.totalBytes > 0 {
                let done = p.phase == .copying ? p.sourceBytesRead : (p.destinationBytes.min() ?? 0)
                Text("\(Int(Double(done) / Double(p.totalBytes) * 100)) % of \(ByteCount.format(p.totalBytes))"
                     + (j.secondsLeft.map { " · \(Int($0 / 60) + 1) min left" } ?? ""))
            }
        } else {
            Text("Nothing copying")
        }
        let queued = model.jobs.filter { $0.state == .queued }.count
        if queued > 0 { Text("\(queued) queued") }
        Text("\(model.sealedToday) sealed today")
        if !sync.tasks.isEmpty {
            Menu("Syncs") {
                ForEach(sync.tasks) { t in
                    let n = sync.state(t.id)
                    if n.work != nil { Button("Stop \(t.name)") { sync.stop(t.id) } }
                    else { Button("Run \(t.name) now") { sync.runNow(t.id) }.disabled(!n.there.a || !n.there.b || !t.problems.isEmpty) }
                }
            }
            if let b = sync.busyText { Text(b) }
        }
        let rules = model.settings.rules.filter(\.enabled).count
        Text(rules == 0 ? "No watch rule" : "\(rules) watch rule\(rules == 1 ? "" : "s") active")
        Divider()
        Button("Open AlphaReplica") {
            NSApp.activate(ignoringOtherApps: true)
            if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true && $0.canBecomeMain }) {
                w.makeKeyAndOrderFront(nil)
            } else { openWindow(id: "main") }
        }
        Button("Show Reports Folder") { NSWorkspace.shared.open(AppSettings.reportsFolder) }
        Button("Settings…") {
            openSettings()
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Quit AlphaReplica") {
            if model.isRunning { model.stop() }
            NSApp.terminate(nil)
        }
    }
}

import ReplicaEngine

final class AppDelegate: NSObject, NSApplicationDelegate {
    var keepRunning: () -> Bool = { false }
    var updateTimer: Timer?
    weak var sync: SyncModel?

    /// A sync at work ends the file it is on cleanly: nothing half done stays behind.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let sync, sync.isBusy else { return .terminateNow }
        sync.stopAll()
        Task { @MainActor in
            for _ in 0..<100 where sync.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)
        Notifier.requestPermission()
    }

    /// With "keep watching" on, closing the window leaves the menu bar item and the watch rules running.
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { !keepRunning() }
}
