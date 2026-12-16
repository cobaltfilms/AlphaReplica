import AppKit
import SwiftUI
import ReplicaUpdate
import ReplicaFeedback

/// `--snapshot-release-notes out.png [--beta] [--offline]` and `--snapshot-update out.png [--beta] [--offline]`:
/// Help › Release Notes… and the update window offering a version three releases ahead, presented as the
/// app presents them (a sheet on the window), from a demo releases-API answer read by the real code. No network.
@MainActor
extension Snapshot {
    /// A releases-API answer as GitHub gives it: newest first, a draft and another product's tag among them.
    static let demoReleasesJSON = Data(#"""
    [
      {"tag_name": "v0.3.0", "name": "AlphaReplica 0.3.0", "draft": false, "prerelease": false, "published_at": "2026-12-18T10:00:00Z",
       "body": "## AlphaReplica 0.3.0\n\n**Two drives at once.** TAPE writes to both LTO drives, spreads a project over several tapes or duplicates it.\n\n## New\n- Release notes for every version in *Help › Release Notes…*\n- Drive cards show the tape, its free space and what the drive is doing\n\n## Fixes\n- A queued copy no longer starts before its card is mounted read-only"},
      {"tag_name": "v0.3.0b2", "name": "AlphaReplica 0.3.0b2", "draft": false, "prerelease": true, "published_at": "2026-12-14T10:00:00Z",
       "body": "- Beta: duplicate sessions\n- Beta: spread over several tapes"},
      {"tag_name": "v0.3.1", "name": "AlphaReplica 0.3.1 (draft)", "draft": true, "prerelease": false, "published_at": null,
       "body": "Not published."},
      {"tag_name": "v0.2.9", "name": "AlphaReplica 0.2.9", "draft": false, "prerelease": false, "published_at": "2026-12-10T10:00:00Z",
       "body": "## Fixes\n- Eject waits for the index to be written\n- The cloud upload of a sealed copy resumes after sleep\n\nSee the [changes](https://github.com/cobaltfilms/AlphaReplica/releases/tag/v0.2.9)."},
      {"tag_name": "tools-v1", "name": "Tools", "draft": false, "prerelease": false, "published_at": "2026-12-09T10:00:00Z", "body": "Not AlphaReplica's."},
      {"tag_name": "v0.2.8", "name": "AlphaReplica 0.2.8", "draft": false, "prerelease": false, "published_at": "2026-12-05T10:00:00Z",
       "body": "**Tape safety fixes.** Formatting reads the tape in the drive first and erases only the volume whose name you typed.\n- `replica tape format --erase` refuses a tape that reads blank"},
      {"tag_name": "v0.2.7", "name": "AlphaReplica 0.2.7", "draft": false, "prerelease": false, "published_at": "2026-12-03T10:00:00Z",
       "body": "- Faster tape writes on Apple silicon\n- AlphaReplica ships its own LTFS"},
      {"tag_name": "v0.2.6", "name": "AlphaReplica 0.2.6", "draft": false, "prerelease": false, "published_at": "2026-12-02T10:00:00Z",
       "body": "- Copy certificates name the operator"}
    ]
    """#.utf8)

    static let demoRunning = "0.2.7"
    static let demoOffer = UpdateInfo(version: "0.3.0", build: "0.3.0",
                                      notes: "## AlphaReplica 0.3.0\n\n**Two drives at once.** (the appcast's copy of the notes)",
                                      url: "https://github.com/cobaltfilms/AlphaReplica/releases/download/v0.3.0/AlphaReplica-0.3.0.zip",
                                      minimumSystemVersion: "14.0")

    static func demoUpdater(beta: Bool) -> UpdateManager {
        let u = UpdateManager(feed: .alphaReplica, currentVersion: demoRunning, defaults: nil)
        u.channel = beta ? .beta : .stable
        return u
    }

    static func demoReleases(offline: Bool) -> [UpdateFeed.Release] {
        offline ? [] : ((try? UpdateFeed.alphaReplica.ownReleases(fromReleasesJSON: demoReleasesJSON)) ?? [])
    }

    static func renderReleaseNotes(to url: URL, beta: Bool, offline: Bool) {
        let updater = demoUpdater(beta: beta)
        let notes = ReleaseNotesCatalog.all(releases: demoReleases(offline: offline), appcasts: [(demoOffer, false)],
                                            product: "AlphaReplica", includeBetas: beta, running: demoRunning)
        renderSheet(ReleaseNotesSheet(updater: updater, preset: ReleaseNotesLoad(notes: notes, fromGitHub: !offline)), to: url)
    }

    static func renderUpdate(to url: URL, beta: Bool, offline: Bool) {
        let updater = demoUpdater(beta: beta)
        let all = ReleaseNotesCatalog.all(releases: demoReleases(offline: offline), appcasts: [],
                                          product: "AlphaReplica", includeBetas: beta, running: demoRunning)
        updater.phase = .available(demoOffer)
        updater.offeredNotes = ReleaseNotesLoad(
            notes: ReleaseNotesCatalog.since(running: demoRunning, offered: demoOffer, from: all, includeBetas: beta, product: "AlphaReplica"),
            fromGitHub: !offline)
        renderSheet(UpdateSheet(updater: updater), to: url)
    }

    /// Presented as the app does, as a sheet on a window, so the sheet gets the size macOS gives it.
    static func renderSheet<V: View>(_ sheet: V, to url: URL) {
        Notifier.offline = true
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let root = Theme.b1.frame(width: 1100, height: 760)
            .sheet(isPresented: .constant(true)) { sheet.preferredColorScheme(.dark).foregroundStyle(Theme.t1) }
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 760)
        let win = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        win.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(2.0))
        guard let sheetWindow = win.attachedSheet, let view = sheetWindow.contentView?.superview ?? sheetWindow.contentView else {
            FileHandle.standardError.write(Data("no sheet was presented\n".utf8)); return
        }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        print(url.path)
        FileHandle.standardError.write(Data("sheet \(Int(sheetWindow.frame.width))×\(Int(sheetWindow.frame.height)) pt\n".utf8))
    }
}

/// `--snapshot-report out.png [--failed] [--long]`: Help › Report a Problem…, from a demo report. No network:
/// the transport is a stand-in that answers 429.
@MainActor
extension Snapshot {
    static func renderReportProblem(to url: URL, failed: Bool, long: Bool) {
        let state = ReportProblem()
        state.transport = { _ in (429, nil) }
        state.report = FeedbackReport(
            kind: .bug,
            summary: long ? String(repeating: "Verification stops at 99 % on the second destination ", count: 5)
                          : "Verification stops at 99 % on the second destination",
            details: long ? String(repeating: "The copy to the SMB share reaches 99 % and waits. ", count: 170)
                          : "1. Offload a card to a RAID and an SMB share.\n2. The RAID seals; the share stays at 99 %.\nExpected: both sealed, or an error.")
        if failed { state.failure = .tooMany }
        renderSheet(ReportProblemSheet(state: state), to: url)
    }
}
