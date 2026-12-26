import AppKit
import SwiftUI

// `AlphaReplica --snapshot out.png [--history] [--size 1440x880]` renders the
// window with demo data to a PNG and exits — how the UI is checked without
// clicking through it. Anything else launches the app.
let args = CommandLine.arguments
// `--no-cockpit` (any snapshot): no Cockpit address set, as everyone outside Cobalt sees AlphaReplica.
MainActor.assumeIsolated { Snapshot.noCockpit = args.contains("--no-cockpit") }
if let i = args.firstIndex(of: "--snapshot-browser"), i + 1 < args.count {
    MainActor.assumeIsolated { Snapshot.renderBrowser(to: URL(fileURLWithPath: args[i + 1])) }
    exit(0)
}
if let i = args.firstIndex(of: "--snapshot-cloud-account"), i + 1 < args.count {
    func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    MainActor.assumeIsolated {
        Snapshot.renderCloudAccount(to: URL(fileURLWithPath: args[i + 1]), service: value("--service") ?? "drive", name: value("--name"),
                                    switchTo: value("--switch-to"), question: value("--question"), check: value("--check"),
                                    values: value("--values"))
    }
    exit(0)
}
if let i = args.firstIndex(of: "--snapshot-media-tools"), i + 1 < args.count {
    if let h = args.firstIndex(of: "--height").flatMap({ $0 + 1 < args.count ? Double(args[$0 + 1]) : nil }) { Snapshot.mediaToolsHeight = h }
    MainActor.assumeIsolated { Snapshot.renderMediaTools(to: URL(fileURLWithPath: args[i + 1])) }
    exit(0)
}
if let i = args.firstIndex(of: "--snapshot-cloud-browser"), i + 1 < args.count {
    MainActor.assumeIsolated { Snapshot.renderCloudBrowser(to: URL(fileURLWithPath: args[i + 1])) }
    exit(0)
}
// `--snapshot-tape-states out.png`: one drive card per state.
if let i = args.firstIndex(of: "--snapshot-tape-states"), i + 1 < args.count {
    MainActor.assumeIsolated { Snapshot.renderTapeStates(to: URL(fileURLWithPath: args[i + 1])) }
    exit(0)
}
// `--snapshot-tape-drive out.png [--erase]`: the LTO drive pane and the Format sheet, side by side.
if let i = args.firstIndex(of: "--snapshot-tape-drive"), i + 1 < args.count {
    MainActor.assumeIsolated { Snapshot.renderTapeDrive(to: URL(fileURLWithPath: args[i + 1]), erase: args.contains("--erase")) }
    exit(0)
}
// `--snapshot-tape-same-name out.png [--refused | --comparing] [--next out2.png]`: a folder of the same name as a listed one: the question.
if let i = args.firstIndex(of: "--snapshot-tape-same-name"), i + 1 < args.count {
    let next = args.firstIndex(of: "--next").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil }
    MainActor.assumeIsolated { Snapshot.renderTapeSameName(to: URL(fileURLWithPath: args[i + 1]), refused: args.contains("--refused"),
                                                           comparing: args.contains("--comparing"), next: next) }
    exit(0)
}
// `--snapshot-release-notes out.png` / `--snapshot-update out.png [--beta] [--offline]`: Help › Release Notes…
// and the update window offering a version three releases ahead, from demo GitHub releases (no network).
if let i = args.firstIndex(of: "--snapshot-release-notes"), i + 1 < args.count {
    MainActor.assumeIsolated { Snapshot.renderReleaseNotes(to: URL(fileURLWithPath: args[i + 1]), beta: args.contains("--beta"), offline: args.contains("--offline")) }
    exit(0)
}
if let i = args.firstIndex(of: "--snapshot-update"), i + 1 < args.count {
    MainActor.assumeIsolated { Snapshot.renderUpdate(to: URL(fileURLWithPath: args[i + 1]), beta: args.contains("--beta"), offline: args.contains("--offline")) }
    exit(0)
}
// `--snapshot-report out.png [--failed] [--long]`: Help › Report a Problem…, with a demo report; --failed: the relay
// refused it (the text kept, Copy / Open on GitHub); --long: past the relay's limits. Nothing is sent.
if let i = args.firstIndex(of: "--snapshot-report"), i + 1 < args.count {
    MainActor.assumeIsolated { Snapshot.renderReportProblem(to: URL(fileURLWithPath: args[i + 1]), failed: args.contains("--failed"), long: args.contains("--long")) }
    exit(0)
}
if let i = args.firstIndex(of: "--snapshot-settings"), i + 1 < args.count {
    let tab = args.firstIndex(of: "--tab").flatMap { $0 + 1 < args.count ? SettingsTab(rawValue: args[$0 + 1]) : nil } ?? .general
    // `--height N`: a taller page, to see a long tab whole.
    let height = args.firstIndex(of: "--height").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 560
    MainActor.assumeIsolated { Snapshot.renderSettings(to: URL(fileURLWithPath: args[i + 1]), tab: tab, height: height) }
    exit(0)
}
// `--pane 1`: the right-hand pane's second tab (OFFLOAD's Project, COPY's Settings).
// `--writing` (with --tape): a session part-way through, for the progress bar.
// `--failed`: the demo's sealed copy ends NOT SEALED on one destination instead (the Try again button).
// `--batch` (with --copy): batches prepared from the command line, waiting for Start.
// `--from-cockpit` (with --copy): a copy Cockpit hands over, on three disks; `--cockpit-idle`: linked, nothing to copy.
// `--report-building`: the demo's sealed copy is still writing its picture report (no Certificate button yet).
// `--middle 1|2` (with --sync): ARCHIVE, RUNS; `--pane 0…3`: RULES, FILTER, WHEN, SAFETY.
// `--tape-demo spread|duplicate|restore|browse|search|unknown` (with --tape): two drives at work; `--pane 1` CATALOGUE, `--left 1` FIND & RESTORE.
if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    let pane = args.firstIndex(of: "--pane").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil }
    MainActor.assumeIsolated {
        Snapshot.writing = args.contains("--writing")
        Snapshot.failed = args.contains("--failed")
        Snapshot.batches = args.contains("--batch")
        Snapshot.cockpitCopies = args.contains("--from-cockpit")
        Snapshot.cockpitIdle = args.contains("--cockpit-idle")
        Snapshot.reportBuilding = args.contains("--report-building")
        Snapshot.tapeDemo = args.firstIndex(of: "--tape-demo").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        Snapshot.tapeLeft = args.firstIndex(of: "--left").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 0
        Snapshot.syncLeft = args.contains("--proposal")
        Snapshot.syncMiddle = args.firstIndex(of: "--middle").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 0
        Snapshot.run(to: URL(fileURLWithPath: args[i + 1]), workspace: Workspace.allCases.first { args.contains("--" + $0.rawValue.lowercased()) } ?? .offload,
                     size: Snapshot.size(from: args), pane: pane)
    }
    exit(0)
}
// `--live-check`: FIND & RESTORE against the Cockpit set in Settings, without a window (LiveCheck.swift).
if args.contains("--live-check") {
    exit(MainActor.assumeIsolated { LiveCheck.run() })
}
if args.contains("--selftest-cockpit-copies") {
    exit(MainActor.assumeIsolated { SelfTest.runCockpitCopies() })
}
if args.contains("--selftest") {
    exit(MainActor.assumeIsolated { SelfTest.run() })
}
AlphaReplicaApp.main()
