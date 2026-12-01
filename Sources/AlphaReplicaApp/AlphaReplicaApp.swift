import SwiftUI
import AppKit

struct AlphaReplicaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model: OffloadModel
    @StateObject private var tape: TapeModel

    init() {
        let m = OffloadModel()
        _model = StateObject(wrappedValue: m)
        _tape = StateObject(wrappedValue: TapeModel(app: m))
    }

    var body: some Scene {
        WindowGroup("AlphaReplica", id: "main") {
            RootView()
                .environmentObject(model)
                .environmentObject(tape)
                .frame(minWidth: 1180, minHeight: 700)
                .onAppear {
                    model.startMonitoring()
                    delegate.keepRunning = { [weak model] in model?.settings.keepRunningInMenuBar ?? false }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 880)
        .commands {
            CommandGroup(replacing: .newItem) {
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
                Button("Show Reports Folder") { NSWorkspace.shared.open(AppSettings.reportsFolder) }
            }
        }

        MenuBarExtra {
            MenuBarContent().environmentObject(model)
        } label: {
            Image(systemName: model.isRunning ? "arrow.triangle.2.circlepath" : "checkmark.shield")
        }
    }
}

/// What is running, what was sealed, and a way back to the window.
struct MenuBarContent: View {
    @EnvironmentObject var model: OffloadModel
    @Environment(\.openWindow) private var openWindow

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

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)
        Notifier.requestPermission()
    }

    /// With "keep watching" on, closing the window leaves the menu bar item and the watch rules running.
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { !keepRunning() }
}
