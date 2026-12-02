import SwiftUI
import ReplicaUpdate

/// The update sheet: what is new, and Install only when nothing is being copied (installing quits).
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
                Spacer()
                buttons
            }
            .font(Theme.ui(11.5))
        }
        .padding(20)
        .frame(width: 520)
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
            if let notes = info.notes, !notes.isEmpty {
                ScrollView {
                    Text(ReleaseNotes.attributed(notes)).font(Theme.ui(11.5)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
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

/// Release notes are Markdown from the appcast: rendered inline, with only https links kept clickable
/// (AlphaShared's rule: a note can never open a file, an app or a custom scheme).
enum ReleaseNotes {
    static func attributed(_ markdown: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var a = (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
        for run in a.runs {
            if let link = run.link, link.scheme?.lowercased() != "https" { a[run.range].link = nil }
        }
        return a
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
