import SwiftUI
import AppKit
import ReplicaFeedback

/// Help › Report a Problem…: the draft lives here, not in the sheet, so closing the sheet or a failed
/// send never loses what was written. Cleared only once the relay has filed the issue.
@MainActor
final class ReportProblem: ObservableObject {
    @Published var showing = false
    @Published var report = FeedbackReport()
    @Published var sending = false
    @Published var failure: FeedbackRelay.Failure?
    /// Filed, but the relay's answer named no GitHub page to open.
    @Published var filedWithoutPage = false
    @Published var copied = false

    /// Stand-in for the snapshot; the app always uses the network.
    var transport: FeedbackRelay.Transport = FeedbackRelay.network
    let diagnostics = FeedbackRelay.diagnostics()

    func present() { failure = nil; filedWithoutPage = false; copied = false; showing = true }

    func send() {
        guard !sending, !report.isEmpty else { return }
        sending = true; failure = nil; copied = false
        let report = report, diagnostics = diagnostics, transport = transport
        Task {
            let outcome = await FeedbackRelay.send(report, diagnostics: diagnostics, transport: transport)
            sending = false
            switch outcome {
            case .filed(let issue):
                self.report = FeedbackReport(kind: report.kind)
                if let issue { NSWorkspace.shared.open(issue); showing = false } else { filedWithoutPage = true }
            case .failed(let f):
                failure = f
            }
        }
    }

    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report.plainText(diagnostics: diagnostics), forType: .string)
        copied = true
    }

    /// GitHub's new-issue page, filled in. When the address cannot hold it all, the whole report is on the clipboard too.
    func openOnGitHub() {
        let (url, cut) = FeedbackRelay.prefilledIssue(for: report, diagnostics: diagnostics)
        if cut { copy() }
        NSWorkspace.shared.open(url)
    }
}

struct ReportProblemCommand: View {
    @ObservedObject var state: ReportProblem
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Report a Problem…") {
            NSApp.activate(ignoringOtherApps: true)
            if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true && $0.canBecomeMain }) {
                w.makeKeyAndOrderFront(nil)
            } else { openWindow(id: "main") }
            state.present()
        }
    }
}

struct ReportProblemSheet: View {
    @ObservedObject var state: ReportProblem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.bubble").font(.system(size: 20)).foregroundStyle(Theme.accent)
                Text("Report a Problem").font(Theme.ui(15, .semibold))
                Spacer()
                Picker("", selection: $state.report.kind) {
                    Text("Problem").tag(FeedbackReport.Kind.bug)
                    Text("Idea").tag(FeedbackReport.Kind.feature)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 160)
            }

            field("Summary") {
                TextField("", text: $state.report.summary,
                          prompt: Text(state.report.kind == .bug ? "What went wrong, in one line" : "The idea, in one line"))
                    .textFieldStyle(.roundedBorder)
                if state.report.summaryIsCut {
                    limitNote("Only the first \(FeedbackReport.summaryLimit) characters of the summary are sent.")
                }
            }

            field(state.report.kind == .bug ? "What happened? Steps to reproduce it, and what you expected"
                                            : "What should AlphaReplica do, and why?") {
                TextEditor(text: $state.report.details)
                    .font(.system(size: 12))
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Theme.b1))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.b4))
                    .frame(height: 150)
                HStack {
                    if state.report.detailsAreCut(diagnostics: state.diagnostics) {
                        limitNote("Too long: only the first \(FeedbackReport.detailsRoom(diagnostics: state.diagnostics)) characters are sent.")
                    }
                    Spacer()
                    Text("\(state.report.details.utf16.count) / \(FeedbackReport.detailsRoom(diagnostics: state.diagnostics))")
                        .font(Theme.mono(9.5)).foregroundStyle(Theme.t3)
                }
            }

            field("Attached automatically") {
                Text(state.diagnostics).font(Theme.mono(10.5)).foregroundStyle(Theme.t2).textSelection(.enabled)
                Text("Nothing else: no log, no volume, card or project name, no path. Add what helps in your own words.")
                    .font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
            }

            Label(FeedbackRelay.publicNotice, systemImage: "globe")
                .font(Theme.ui(11)).foregroundStyle(Theme.t2)
                .fixedSize(horizontal: false, vertical: true)

            if let f = state.failure { failureBox(f) }
            if state.filedWithoutPage {
                Label("Sent. The issue is on github.com/cobaltfilms/AlphaReplica/issues.", systemImage: "checkmark.circle")
                    .font(Theme.ui(11)).foregroundStyle(Theme.ok)
            }

            HStack {
                Button(state.copied ? "Copied" : "Copy Report") { state.copy() }
                    .buttonStyle(ConsoleButtonStyle())
                    .disabled(state.report.isEmpty)
                Spacer()
                Button(state.filedWithoutPage ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(ConsoleButtonStyle())
                Button(state.sending ? "Sending…" : "Send") { state.send() }
                    .keyboardShortcut(.defaultAction).buttonStyle(ConsoleButtonStyle(primary: true))
                    .disabled(state.report.isEmpty || state.sending)
            }
            .font(Theme.ui(11.5))
        }
        .padding(20)
        .frame(width: 560)
        .background(Theme.b2)
    }

    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(Theme.ui(11)).foregroundStyle(Theme.t2)
            content()
        }
    }

    private func limitNote(_ s: String) -> some View {
        Label(s, systemImage: "scissors").font(Theme.ui(10.5)).foregroundStyle(Theme.warn)
    }

    /// The text stays; the operator can copy it or file it on GitHub themselves.
    private func failureBox(_ f: FeedbackRelay.Failure) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Not sent. \(f.message)", systemImage: "exclamationmark.triangle")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
            Text("Your text is kept. Send it again, copy it, or open the issue on GitHub yourself (a GitHub account is needed there).")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t2)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open on GitHub…") { state.openOnGitHub() }
                .buttonStyle(ConsoleButtonStyle(small: true))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.warn.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.warn.opacity(0.35)))
    }
}
