import SwiftUI
import AppKit
import ReplicaUpdate

/// The update sheet: what is new since the running version (every version a user skipped), and Install
/// only when nothing is being copied (installing quits).
struct UpdateSheet: View {
    @ObservedObject var updater: UpdateManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 24)).foregroundStyle(Theme.accent)
                Text(title).font(Theme.ui(15, .semibold))
            }
            content
            HStack {
                if case .available = updater.phase {
                    Button("All Release Notes…") { updater.presentReleaseNotes(closingUpdateSheet: true) }
                }
                Spacer()
                buttons
            }
            .font(Theme.ui(11.5))
        }
        .padding(20)
        .frame(width: 560)
    }

    var icon: String {
        switch updater.phase {
        case .available: return "arrow.down.circle"
        case .failed: return "exclamationmark.triangle"
        case .upToDate: return "checkmark.seal"
        default: return "arrow.triangle.2.circlepath"
        }
    }

    var title: String {
        switch updater.phase {
        case .idle, .checking: return "Checking for updates…"
        case .upToDate: return "AlphaReplica \(updater.currentVersion) is up to date"
        case .available(let i): return "AlphaReplica \(i.version) is available"
        case .downloading: return "Downloading the update…"
        case .installing: return "Checking and installing…"
        case .manualInstall: return "Install the update by hand"
        case .failed: return "Update"
        }
    }

    /// The notes of every version since the running one; the appcast's own while GitHub is asked.
    func notes(_ info: UpdateInfo) -> [ReleaseNote] {
        updater.offeredNotes?.notes
            ?? ReleaseNotesCatalog.since(running: updater.currentVersion, offered: info, from: [],
                                         includeBetas: updater.channel == .beta, product: updater.feed.product)
    }

    @ViewBuilder var content: some View {
        switch updater.phase {
        case .idle, .checking:
            ProgressView().controlSize(.small)
        case .upToDate:
            Text("You have the latest version on the \(updater.channel.label.lowercased()) channel.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t2)
        case .available(let info):
            Text("You have \(updater.currentVersion). The update is checked before it replaces this copy: AlphaReplica's own Developer ID signature, Apple's notarization, and the version that was offered.")
                .font(Theme.ui(11)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
            let list = notes(info).filter { !$0.body.isEmpty }
            if !list.isEmpty {
                HStack(spacing: 6) {
                    Caps(list.count == 1 ? "What's new" : "What's new since \(updater.currentVersion) · \(list.count) versions")
                    Spacer()
                    if updater.offeredNotes == nil {
                        ProgressView().controlSize(.mini)
                    } else if updater.offeredNotes?.fromGitHub == false {
                        Text("GitHub not reached: this version's notes only").font(Theme.mono(9.5)).foregroundStyle(Theme.t3)
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(list) { note in
                            VStack(alignment: .leading, spacing: 6) {
                                if note.id != list.first?.id { Rectangle().fill(Theme.b4).frame(height: 1).padding(.bottom, 6) }
                                if list.count > 1 { ReleaseHeader(note: note, current: nil) }
                                MarkdownNotes(text: ReleaseNotesText.droppingVersionHeading(note.body, product: updater.feed.product))
                            }
                        }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 300)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x121212)))
            }
            if let busy = updater.installBlocker() {
                Text(busy).font(Theme.ui(11)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            } else if let manual = updater.manualInstallReason {
                Text(manual).font(Theme.ui(11)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
            }
        case .downloading(let f):
            ProgressView(value: f).progressViewStyle(.linear)
        case .installing:
            ProgressView().controlSize(.small)
            Text("AlphaReplica quits, is replaced, and opens again.").font(Theme.ui(11)).foregroundStyle(Theme.t2)
        case .manualInstall(_, let reason):
            Text(reason).font(Theme.ui(11.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
            Text("The release page has opened in your browser.").font(Theme.ui(11)).foregroundStyle(Theme.t3)
        case .failed(let m):
            Text(m).font(Theme.ui(11.5)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    @ViewBuilder var buttons: some View {
        switch updater.phase {
        case .available(let info):
            Button("Later") { dismiss() }.keyboardShortcut(.cancelAction)
            Button(updater.manualInstallReason == nil ? "Install and Relaunch" : "Open the Release Page") { updater.downloadAndInstall(info) }
                .keyboardShortcut(.defaultAction).disabled(updater.installBlocker() != nil)
        case .downloading, .installing:
            EmptyView()
        case .manualInstall(let page, _):
            Button("Open the Release Page Again") { NSWorkspace.shared.open(page) }
            Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
        default:
            Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
        }
    }
}

extension UpdateManager {
    /// Show every version's notes. A sheet cannot sit on a sheet: the update window closes first.
    func presentReleaseNotes(closingUpdateSheet: Bool = false) {
        guard showingSheet || closingUpdateSheet else { showingReleaseNotes = true; return }
        showingSheet = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.showingReleaseNotes = true }
    }
}

/// Help › Release Notes…: brings the window back (it may be closed, AlphaReplica watching from the
/// menu bar) and shows the notes on it.
struct ReleaseNotesCommand: View {
    @ObservedObject var updater: UpdateManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Release Notes…") {
            NSApp.activate(ignoringOtherApps: true)
            if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true && $0.canBecomeMain }) {
                w.makeKeyAndOrderFront(nil)
            } else { openWindow(id: "main") }
            updater.presentReleaseNotes()
        }
    }
}

/// Every published version's notes, newest first, the running one marked: read anonymously from
/// AlphaReplica's GitHub releases (betas on the beta channel only), the appcasts' when GitHub is out
/// of reach. AlphaShared's ReleaseNotesView, in the console look.
struct ReleaseNotesSheet: View {
    @ObservedObject var updater: UpdateManager
    /// Notes given at once (the snapshot); nil: read them.
    var preset: ReleaseNotesLoad?
    @Environment(\.dismiss) private var dismiss
    @State private var load: ReleaseNotesLoad?
    @State private var loading = true

    var body: some View {
        VStack(spacing: 0) {
            header
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .frame(width: 640, height: 580)
        .background(Theme.b2)
        .task {
            if let preset { load = preset; loading = false } else { await reload() }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").font(.system(size: 15)).foregroundStyle(Theme.accent)
            Text("Release Notes").font(Theme.ui(15, .semibold))
            Spacer()
            Text("you have \(updater.currentVersion) · \(updater.channel.label.lowercased())").font(Theme.mono(10)).foregroundStyle(Theme.t3)
            Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(ConsoleButtonStyle(small: true)).help("Reload").disabled(loading)
        }
        .padding(.horizontal, 16).frame(height: 48)
        .background(Theme.b3)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private var footer: some View {
        HStack {
            Text(sourceNote).font(Theme.mono(9.5)).foregroundStyle(Theme.t3).lineLimit(1)
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(ConsoleButtonStyle(primary: true))
        }
        .padding(.horizontal, 16).frame(height: 46)
        .background(Theme.b3)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private var sourceNote: String {
        guard let load, !loading else { return "github.com/cobaltfilms/AlphaReplica/releases" }
        return load.fromGitHub ? "github.com/cobaltfilms/AlphaReplica/releases · \(load.notes.count) versions"
                               : "GitHub not reached: what the update feed says"
    }

    @ViewBuilder private var content: some View {
        if loading {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading the release notes…").font(Theme.ui(11.5)).foregroundStyle(Theme.t2)
            }
        } else if let notes = load?.notes, !notes.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(notes) { note in
                        let current = note.version == updater.currentVersion
                        VStack(alignment: .leading, spacing: 8) {
                            ReleaseHeader(note: note, current: current)
                            let body = ReleaseNotesText.droppingVersionHeading(note.body, product: updater.feed.product)
                            if body.isEmpty {
                                Text("No notes for this version.").font(Theme.ui(11)).foregroundStyle(Theme.t3)
                            } else {
                                MarkdownNotes(text: body)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .raised(current ? Theme.rgb(0x1F1B2E) : Theme.b3)
                        .overlay(alignment: .leading) {
                            if current { Rectangle().fill(Theme.accent).frame(width: 2).padding(.vertical, 6) }
                        }
                    }
                }
                .textSelection(.enabled)
                .padding(14)
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark").font(.system(size: 26)).foregroundStyle(Theme.t3)
                Text("Couldn't read the release notes.").font(Theme.ui(12)).foregroundStyle(Theme.t2)
                Text("Check the connection and Reload.").font(Theme.ui(11)).foregroundStyle(Theme.t3)
            }
        }
    }

    private func reload() async {
        loading = true
        load = await updater.fetchAllReleaseNotes()
        loading = false
    }
}

/// A version's title line: name, BETA, the running one, date.
struct ReleaseHeader: View {
    let note: ReleaseNote
    /// Is it the running version (nil: not shown)?
    let current: Bool?

    var body: some View {
        HStack(spacing: 8) {
            Text(note.title).font(Theme.ui(13, .semibold)).foregroundStyle(Theme.t1)
            if note.prerelease { Pill(text: "Beta", style: .warn) }
            if current == true { Pill(text: "Installed", style: .accent) }
            Spacer()
            if !note.date.isEmpty { Text(note.date).font(Theme.mono(10)).foregroundStyle(Theme.t3) }
        }
    }
}

/// Release notes' Markdown as text: headings, lists, rules (`ReleaseNotesText.blocks`), and inline
/// emphasis, code and links where only https stays a link (`ReleaseNotesText.inline`).
struct MarkdownNotes: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(ReleaseNotesText.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let content):
                    Text(ReleaseNotesText.inline(content))
                        .font(Theme.ui(level <= 1 ? 13.5 : (level == 2 ? 12.5 : 11.5), .semibold))
                        .foregroundStyle(Theme.t1).padding(.top, 4)
                case .bullet(let indent, let content):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(indent > 0 ? "◦" : "•").font(Theme.ui(11.5)).foregroundStyle(Theme.accent)
                        Text(ReleaseNotesText.inline(content)).font(Theme.ui(11.5)).foregroundStyle(Theme.t2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(indent) * 14)
                case .numbered(let marker, let content):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(marker).font(Theme.mono(11)).foregroundStyle(Theme.t3)
                        Text(ReleaseNotesText.inline(content)).font(Theme.ui(11.5)).foregroundStyle(Theme.t2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                case .paragraph(let content):
                    Text(ReleaseNotesText.inline(content)).font(Theme.ui(11.5)).foregroundStyle(Theme.t2)
                        .fixedSize(horizontal: false, vertical: true)
                case .rule:
                    Rectangle().fill(Theme.b4).frame(height: 1).padding(.vertical, 4)
                case .blank:
                    Spacer().frame(height: 3)
                }
            }
        }
        .tint(Theme.accent)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Second lock on the same door: whatever reaches a Text here as a link, only https is opened.
        .environment(\.openURL, OpenURLAction { url in
            ReleaseNotesText.allowsLink(url) ? .systemAction : .discarded
        })
    }
}

/// Settings › Updates.
struct UpdateSettingsView: View {
    @EnvironmentObject var model: OffloadModel
    @EnvironmentObject var updater: UpdateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Updates", note: "version \(updater.currentVersion)")
            Toggle("Check for updates automatically", isOn: $model.settings.updates.automatic)
                .toggleStyle(.checkbox).padding(.horizontal, 12).padding(.vertical, 2)
            HStack {
                Picker("Channel", selection: Binding(get: { model.settings.updates.channel }, set: { c in
                    model.settings.updates.channel = c
                    updater.switchChannel(to: c)
                })) {
                    ForEach(UpdateChannel.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).frame(width: 160)
                Spacer()
                Button("Check Now") { updater.check(userInitiated: true) }.buttonStyle(ConsoleButtonStyle(small: true))
            }
            .padding(.horizontal, 12).padding(.top, 6)
            Text(note).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Theme.ui(11.5))
    }

    var note: String {
        var s = "From github.com/cobaltfilms/AlphaReplica, read anonymously. An update is installed only if it carries AlphaReplica's signature and Apple's notarization, and never while copies run."
        if let d = updater.lastChecked {
            let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .short
            s += " Last checked \(f.string(from: d))."
        }
        return s
    }
}
