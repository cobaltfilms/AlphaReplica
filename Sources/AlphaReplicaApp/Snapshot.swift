import AppKit
import SwiftUI
import ReplicaEngine
import ReplicaBatch
import ReplicaKit
import ReplicaHash
import ReplicaTape
import ReplicaCockpit
import ReplicaCloud
import ReplicaUpdate
import ReplicaMHL
import ReplicaSync

/// Renders RootView with a realistic, partly real state: the sealed job is a
/// genuine copy of a small generated card (engine, MHL, certificate), the
/// running ones carry fixed progress values.
@MainActor
enum Snapshot {
    static func size(from args: [String]) -> CGSize {
        if let i = args.firstIndex(of: "--size"), i + 1 < args.count {
            let p = args[i + 1].split(separator: "x").compactMap { Double($0) }
            if p.count == 2 { return CGSize(width: p[0], height: p[1]) }
        }
        return CGSize(width: 1440, height: 880)
    }

    /// `--writing`: the TAPE snapshot shows a session part-way through.
    static var writing = false
    /// `--left 1` (with --tape): FIND & RESTORE on the left.
    static var tapeLeft = 0

    static func run(to url: URL, workspace: Workspace, size: CGSize, pane: Int? = nil) {
        Notifier.offline = true
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let model = demoModel()
        if let pane, let mode = workspace.mode { model.paneTab[mode] = pane }
        if batches { model.batches = demoBatches() }
        if cockpitCopies { demoCockpitCopies(model.cockpitCopies) }
        if cockpitIdle { model.cockpitCopies.demo([], volumes: [], picks: [:]) }
        let tape = demoTape(model)
        let host = NSHostingView(rootView: RootView(workspace: workspace, tapeTabs: (tapeLeft, pane ?? 0), syncTabs: (syncMiddle, pane ?? 0)).environmentObject(model).environmentObject(tape)
            .environmentObject(demoSync(model))
            .environmentObject(UpdateManager(feed: .alphaReplica, currentVersion: ReplicaVersion.string, defaults: nil)))
        host.frame = CGRect(origin: .zero, size: size)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        print(url.path)
    }

    static var syncMiddle = 0
    /// The plan on screen is one that a script left.
    static var syncLeft = false
    /// Three syncs of invented libraries; the first one compared, with a line of every kind.
    static func demoSync(_ app: OffloadModel) -> SyncModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-demo-sync", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        func dir(_ p: String) -> String {
            let u = root.appendingPathComponent(p); try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u.path
        }
        let store = SyncStore(root: root.appendingPathComponent("syncs"))
        var t = SyncTask(name: "Library and backup", a: dir("LIBRARY"), b: dir("NAS/BACKUP"))
        t.schedule.times = [.init(every: .day, at: "02:00"), .init(every: .week, at: "18:30", weekdays: [2, 6]), .init(every: .month, at: "03:00", weekdays: [1], nth: -1)]
        t.filter = SyncFilter(leaveOut: ["*.db", "System_Backups"], rules: .init(.all, [.init(.extension, .is, "mov, mkv, mp4, srt"), .init(.size, .under, "200 GB")], groups: [.init(.none, [.init(.name, .contains, "draft")])]))
        t.created = Date(timeIntervalSince1970: 1)
        var u = SyncTask(name: "Laptop projects", a: dir("Projects"), b: dir("RAID/Projects")); u.schedule.whenFilesChange = true; u.created = Date(timeIntervalSince1970: 2)
        var v = SyncTask(name: "Shuttle to edit", a: "/Volumes/SHUTTLE_07", b: dir("RAID/IN")); v.schedule.whenBothAppear = true; v.created = Date(timeIntervalSince1970: 3)
        for x in [t, u, v] { try? store.save(x) }
        let nl = "Series/Northern Line", nb = "Series/Northern Line (2019)", date = 1_790_000_000.0
        func file(_ p: String, _ gb: Double) -> SyncFile { SyncFile(path: p, size: UInt64(gb * 1e9), modified: Date(timeIntervalSince1970: date)) }
        var p = SyncPlan(); p.same = 110_285
        p.conflicts = [.init(a: file("Films/Salt Harbour/Salt Harbour.srt", 0.000096), b: file("Films/Salt Harbour/Salt Harbour.srt", 0.000094), why: "changed on both sides since the last sync")]
        p.gone = (1...12).map { .init(side: .b, file: file("Series/Paper Boats/S01E\(String(format: "%02d", $0)).mkv", 1.1), was: "Series/Paper Boats/S01E\(String(format: "%02d", $0)).mkv", why: "removed on A since the last sync") }
        p.held = [.init(side: .a, file: file("Films/The Gardner (2008)/The Gardner.mkv", 4.1), like: "Films/The Gardener (2008)", why: "folder: the names differ by a letter or two")]
        p.copies = [.init(from: .a, file: file(nl + "/Season 3/S03E01.mov", 1.24), to: nb + "/S03E01.mov"), .init(from: .b, file: file("Films/Low Tide (1974)/Low Tide.mkv", 0.86), to: "Films/Low Tide (1974)/Low Tide.mkv")]
        p.replaces = [.init(from: .a, file: file("Catalogue.xlsx", 0.0012), target: file("Catalogue.xlsx", 0.0011), why: "changed on A since the last sync")]
        p.removes = [.init(side: .b, file: file("Trailers/old cut.mov", 0.4), why: "removed on A since the last sync")]
        p.renamed = (1...48).map { .init(a: file(nl + "/Season 1/S01E\($0).mov", 0.45), b: file(nb + "/S01E\($0).mov", 0.45)) }
        p.duplicates = [.init(side: .b, file: file("Series/Baltic (1978)/Baltic.mp4", 0.78), like: "Films/Baltic (1978)/Baltic.mp4", why: "the other side has it once")]
        let m = SyncModel(app: app, store: store), now = Date()
        var r = SyncRecord(start: now.addingTimeInterval(-36_000), end: now.addingTimeInterval(-35_400)); r.copied = 14; r.replaced = 3; r.bytes = 21_600_000_000; r.toDecide = 3
        var bad = SyncRecord(start: now.addingTimeInterval(-122_400), end: now.addingTimeInterval(-122_000)); bad.copied = 2; bad.failed = 1; bad.details = ["B: Films/Low Tide (1974)/Low Tide.mkv: not copied: the file changed since the comparison"]
        var c = SyncRecord(kind: .check, start: now.addingTimeInterval(-900_000), end: now.addingTimeInterval(-800_000)); c.copied = 111_440; c.bytes = 13_200_000_000_000
        func kept(_ p: String, _ why: SyncArchive.Why, _ days: Double, _ size: UInt64) -> SyncArchive.Entry { .init(id: "\(days)/\(p)", side: .b, path: p, why: why, archived: now.addingTimeInterval(-days * 86400), size: size, modified: now.addingTimeInterval(-days * 2e5)) }
        m.demo(t.id, SyncDocument(p, a: t.url(.a), b: t.url(.b)), runs: [r, bad, c],
               archive: [kept("Films/Salt Harbour/Salt Harbour.srt", .replaced, 1, 94_000), kept("Films/Salt Flats (1962)/Salt Flats.mkv", .removed, 5, 2_310_000_000), kept("Films/Salt Harbour/Salt Harbour.srt", .replaced, 14, 93_000)])
        if syncLeft {
            var q = SyncPlan()
            for (name, old, why) in [("Low Tide (1974)", "Low Tide.avi", "720x400, 88 min. A 1920x1080 one stays, the same length"), ("Salt Flats (1962)", "Salt Flats.mp4", "656x480, 102 min. A 988x720 one stays"), ("Paper Boats copy", "Paper Boats.mkv", "the same contents as in Series/Paper Boats")] {
                let u = t.url(.b).appendingPathComponent("Films/\(name)/\(old)")
                try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try? Data(count: 1).write(to: u)
                q.removes.append(.init(side: .b, file: SyncFile(path: "Films/\(name)/\(old)", size: 1, modified: nil), why: why))
            }
            try? store.propose(SyncDocument(q, a: t.url(.a), b: t.url(.b)), t, note: "Older versions and duplicates. Everything goes to the archive of B.")
            m.reload(); m.showProposal(t.id); m.selected = t.id
            return m
        }
        if let lines = m.state(t.id).sheet?.groups(.copiesToA, "").flatMap(\.lines) { m.pick(lines, t.id) }
        return m
    }

    static func renderBrowser(to url: URL) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: FolderBrowser(title: "Choose where copies go", action: "Add", start: URL(fileURLWithPath: "/Volumes"),
                                                         allowsNewFolder: true) { _ in })
        host.frame = CGRect(x: 0, y: 0, width: 820, height: 520)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// `--snapshot-cloud-account out.png [--service drive] [--name x] [--values k=v,k=v]
    /// [--check testing|works|failed|pinned|bucket]`: the New cloud account sheet at its ideal size, the
    /// size a sheet is given — how a field cut off by the sheet's height is seen — or the test that
    /// follows Create.
    static func renderCloudAccount(to url: URL, service: String, name: String?, switchTo: String? = nil, question: String? = nil,
                                   check: String? = nil, values: String? = nil) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        // Presented as the app does, as a sheet on a window, so the sheet gets the height macOS gives it.
        let model = demoModel()
        let root = Color.clear.frame(width: 1100, height: 760)
            .sheet(isPresented: .constant(true)) {
                CloudAccountSheet(initialService: service, initialName: name, switchTo: switchTo,
                                  question: question.flatMap(demoQuestion), values: demoValues(values), testing: check == "testing",
                                  result: check.flatMap(demoCheck)) { _ in }.environmentObject(model)
            }
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 760)
        let win = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        win.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(switchTo == nil ? 2.0 : 3.0))
        guard let sheet = win.attachedSheet, let view = sheet.contentView?.superview ?? sheet.contentView else {
            FileHandle.standardError.write(Data("no sheet was presented\n".utf8)); return
        }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        FileHandle.standardError.write(Data("sheet \(Int(sheet.frame.width))×\(Int(sheet.frame.height)) pt\n".utf8))
    }

    /// "k=v,k=v" → form values.
    static func demoValues(_ s: String?) -> [String: String] {
        var out: [String: String] = [:]
        for kv in (s ?? "").split(separator: ",") {
            guard let eq = kv.firstIndex(of: "=") else { continue }
            out[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
        }
        return out
    }

    /// What the account test can say (`--check works|failed|pinned|bucket`), worded as it is.
    static func demoCheck(_ kind: String) -> AccountCheck? {
        switch kind {
        case "works": return AccountCheck(verdict: .works, message: "Works: 3 buckets found.")
        case "bucket": return AccountCheck(verdict: .worksInBucketOnly,
                                           message: "Works with bucket “rushes-2026”. The key cannot list your other buckets: that is fine, the destination's folder starts with “rushes-2026/”.",
                                           detail: "operation error S3: ListBuckets, https response error StatusCode: 403, api error AccessDenied: Access Denied")
        case "pinned": return AccountCheck(verdict: .works, message: "Works: 4 items at the top.",
                                           hostKey: "ssh-ed25519 SHA256:rMu2GXLIUuaVlzF+HUXsBRqLyIU79vGGomkjob9tlqs")
        case "failed":
            let raw = "couldn't list files: 401 Unauthorized: 401 Unauthorized"
            return AccountCheck(verdict: .fails, message: RcloneErrorText.describe(raw, backend: "webdav"), detail: raw)
        default: return nil
        }
    }

    /// Questions rclone asks while setting an account up, as it words them (`--question shared|yesno|driveok`).
    static func demoQuestion(_ kind: String) -> RemoteQuestion? {
        let option: [String: Any]
        switch kind {
        case "shared":
            option = ["Name": "config_team_drive", "Help": "Shared Drive", "Exclusive": true, "Type": "string",
                      "Examples": [["Value": "0AAbCdEfGhIjKlMnUk9", "Help": "Productions"], ["Value": "0ABcDeFgHiJkLmNoUk9", "Help": "Rushes 2026"]]]
        case "yesno":
            option = ["Name": "config_change_team_drive", "Help": "Configure this as a Shared Drive (Team Drive)?", "Type": "bool",
                      "DefaultStr": "false", "Exclusive": true, "Examples": [["Value": "true", "Help": "Yes"], ["Value": "false", "Help": "No"]]]
        case "driveok":
            option = ["Name": "config_drive_ok", "Help": "Drive OK?\n\nFound drive \"root\" of type \"business\"\nURL: https://example-my.sharepoint.com/personal/rushes/Documents",
                      "Type": "bool", "DefaultStr": "true", "Exclusive": true, "Examples": [["Value": "true", "Help": "Yes"], ["Value": "false", "Help": "No"]]]
        default: return nil
        }
        return RemoteQuestion(remote: "demo", state: "*demo", option: RcloneOption(json: option))
    }

    /// `--snapshot-cloud-browser out.png`: the cloud folder browser on demo folders.
    static func renderCloudBrowser(to url: URL) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let demo: [String: [String]] = ["": ["Admin", "Rushes", "Shared with the lab"], "Rushes": ["Archive 2025", "PEX", "Short film"],
                                        "Rushes/PEX": ["DAY01", "DAY02"]]
        let host = NSHostingView(rootView: CloudFolderBrowser(remote: "info@example.com", start: "Rushes",
                                                              load: { p in demo[p] ?? [] }) { _ in })
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 460)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// Two LTO-8 drives, a tape in drive 1 (blank, or an LTFS tape with --erase): the drives pane and the Format sheet.
    static func renderTapeDrive(to url: URL, erase: Bool) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Notifier.offline = true
        let m = demoModel()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-demo-drive-\(UUID().uuidString)", isDirectory: true)
        m.settings.tape.driver = "ltfs"
        m.settings.tape.drive = "1"
        let t = TapeModel(app: m, catalogURL: tmp.appendingPathComponent("tapes.sqlite"), openCatalogueNow: true)
        t.setDriveList([TapeDrive(id: "0", model: "LTO-8 HH", serial: "10WT000001"), TapeDrive(id: "1", model: "LTO-8 HH", serial: "10WT000002")])
        t.driveStates["0"]?.holds = .empty
        t.driveStates["1"]?.holds = erase ? .tape("ARCLTO8_117") : .blank
        t.preflight = [PreflightCheck(title: "LTFS 2.4.9.1", state: .ok, detail: "shipped with AlphaReplica"),
                       PreflightCheck(title: "macFUSE 5.5.0", state: .ok, detail: "installed")]
        let view = HStack(alignment: .top, spacing: 0) {
            DrivesPane(tab: 0).frame(width: 350, height: 560)
            FormatTapeSheet(drive: "1").background(Theme.b1)
        }
        .environmentObject(m).environmentObject(t)
        render(view, size: CGSize(width: 790, height: 560), to: url)
        try? FileManager.default.removeItem(at: tmp)
    }

    /// `--snapshot-tape-same-name out.png [--refused | --comparing] [--next out2.png]`: the TAPE list (a
    /// merged item, a renamed one) and the question a folder of the same name as a listed one opens,
    /// over the TAPE workspace. `--refused`: the merge refused, with the list of the paths that differ;
    /// `--comparing`: the comparison going on (progress, Stop). `--next`: the same view, kept, after
    /// Cancel: the next folder's question — its own suggested name, nothing kept from the first.
    static func renderTapeSameName(to url: URL, refused: Bool, comparing: Bool = false, next: URL? = nil) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Notifier.offline = true
        let m = demoModel()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-demo-same-\(UUID().uuidString)", isDirectory: true)
        m.settings.tape.driver = "ltfs"
        m.settings.tape.newTapePrefix = "ARCLTO8_"
        m.settings.tape.padDigits = 3
        let t = TapeModel(app: m, catalogURL: tmp.appendingPathComponent("tapes.sqlite"), openCatalogueNow: true)
        t.setDriveList([TapeDrive(id: "0", model: "LTO-8 HH", serial: "10WT000001"), TapeDrive(id: "1", model: "LTO-8 HH", serial: "10WT000002")])
        t.driveStates["0"]?.holds = .blank
        t.driveStates["1"]?.holds = .empty
        let GB: UInt64 = 1_000_000_000
        let u = { (name: String, path: String, bytes: UInt64, merged: [String]) in
            TapeSession.Unit(name: name, source: URL(fileURLWithPath: path), pathOnTape: name, bytes: bytes, merged: merged.map { URL(fileURLWithPath: $0) })
        }
        t.units = [u("RUSHES", "/Volumes/RAID_A/FILM_A/RUSHES", 1_840 * GB, []),
                   u("SOUND", "/Volumes/RAID_A/FILM_A/SOUND", 96 * GB, ["/Volumes/RAID_B/FILM_B/SOUND"]),
                   u("FILM_B_GRADE", "/Volumes/RAID_B/FILM_B/GRADE", 410 * GB, [])]
        t.addUnits([URL(fileURLWithPath: "/Volumes/RAID_B/FILM_B/RUSHES"), URL(fileURLWithPath: "/Volumes/RAID_C/FILM_C/SOUND"),
                    URL(fileURLWithPath: "/Volumes/RAID_B/FILM_B/VFX")])
        guard let clash = t.sameName else { FileHandle.standardError.write(Data("no question was asked\n".utf8)); return }
        if refused {
            var r = TapeMerge.Report(sources: clash.existing.sources + [clash.folder])
            for i in 1...23 {
                let path = String(format: "DAY_%02d/A%03d_C%03d.MXF", (i + 1) / 2, 7 + i % 3, i * 4)
                let size: UInt64 = 3_221_225_472 + UInt64(i) * 4096
                let why: String = i % 4 == 0 ? "\(size) bytes in /Volumes/RAID_A/FILM_A/RUSHES, 3221225472 in /Volumes/RAID_B/FILM_B/RUSHES"
                                             : "same size, different contents"
                r.conflicts.append(TapeMerge.Conflict(path: path, why: why))
            }
            t.mergeState = .refused(r.refusal(name: clash.existing.name) ?? "")
        } else if comparing {
            t.mergeState = .comparing(TapeMerge.Progress(entries: 18_204, read: 412 * GB, toRead: 1_150 * GB))
        }
        let view = HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                SectionLabel(title: "Films", note: "never split across tapes")
                ForEach(t.units) { FilmCard(u: $0) }
                Spacer(minLength: 0)
            }
            .frame(width: 340, height: 700).background(Theme.b2)
            Theme.b1.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay { SameNameOverlay() }
        .environmentObject(m).environmentObject(t)
        // One view, kept: with `--next` the second question is drawn by the same view after Cancel.
        let host = NSHostingView(rootView: view.preferredColorScheme(.dark).foregroundStyle(Theme.t1))
        host.frame = CGRect(origin: .zero, size: CGSize(width: 980, height: 700))
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        func capture(_ to: URL) {
            RunLoop.main.run(until: Date().addingTimeInterval(1.0))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: to)
            print(to.path)
        }
        capture(url)
        if let next {
            try? t.answerSameName(.cancel)
            print("next question: \(t.sameName?.folder.path ?? "none"), suggested \(t.sameName?.suggestion ?? "-")")
            capture(next)
        }
        try? FileManager.default.removeItem(at: tmp)
    }

    /// `--snapshot-tape-states out.png`: one drive card per state (free, not mounted, mounted
    /// read-only, writing, asked by Cockpit, held by another program, unmounting, blank).
    static func renderTapeStates(to url: URL) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Notifier.offline = true
        let m = demoModel()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-demo-states-\(UUID().uuidString)", isDirectory: true)
        m.settings.tape.driver = "ltfs"
        m.settings.tape.drive = "none"   // no card drawn as the selected one
        let t = TapeModel(app: m, catalogURL: tmp.appendingPathComponent("tapes.sqlite"), openCatalogueNow: true)
        seedCatalogue(t)
        let states: [(String, (inout DriveInfo) -> Void)] = [
            ("Free", { $0.holds = .empty }),
            ("Not mounted", { $0.holds = .tape("ARCLTO8_117"); $0.seen = Date() }),
            ("Mounted read-only", { $0.holds = .tape("ARCLTO8_116"); $0.mount = .readOnly(URL(fileURLWithPath: "/Volumes/ARCLTO8_116")) }),
            ("Writing", { $0.holds = .tape("ARCLTO8_118"); $0.mount = .readWrite; $0.activity = .writing(bytesPerSecond: 258e6) }),
            ("Asked by Cockpit", { $0.holds = .empty; $0.activity = .waitingForTape("ARCLTO8_115") }),
            ("Held by another program", { $0.holds = .unknown; $0.heldBy = DriveHolder(owner: "Canister", tape: "ARCLTO8_114", mountPoint: nil, isAlphaReplica: false) }),
            ("Unmounting", { $0.holds = .tape("ARCLTO8_117"); $0.mount = .readWrite; $0.activity = .unmounting }),
            ("Blank", { $0.holds = .blank }),
            ("Ejected", { $0.holds = .ejected("ARCLTO8_113") }),
        ]
        t.setDriveList(states.indices.map { TapeDrive(id: "\($0)", model: "LTO-8 HH", serial: String(format: "10WT%06d", $0 + 1)) })
        for (i, s) in states.enumerated() { s.1(&t.driveStates["\(i)"]!) }
        let grid = VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<(states.count + 3) / 4, id: \.self) { row in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array((row * 4)..<min(states.count, row * 4 + 4)), id: \.self) { i in
                        VStack(alignment: .leading, spacing: 0) {
                            SectionLabel(title: states[i].0, note: "drive \(i)")
                            DriveCardView(d: t.driveStates["\(i)"]!, format: {})
                        }
                        .frame(width: 350)
                    }
                }
            }
        }
        .padding(.bottom, 8)
        .background(Theme.b2)
        .environmentObject(m).environmentObject(t)
        render(grid, size: CGSize(width: 1400, height: 660), to: url)
        try? FileManager.default.removeItem(at: tmp)
    }

    static func render<V: View>(_ view: V, size: CGSize, to url: URL) {
        let host = NSHostingView(rootView: view.preferredColorScheme(.dark).foregroundStyle(Theme.t1))
        host.frame = CGRect(origin: .zero, size: size)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        print(url.path)
    }

    /// RAW tools as they are on this Mac (what is installed, strays in the Plugins folder).
    /// `--snapshot-settings out.png [--tab general|notifications|cloud|media|tape|updates]`: one tab of
    /// Settings (⌘,), at the window's size, with the demo data.
    static func renderSettings(to url: URL, tab: SettingsTab, height: Double = 560) {
        Notifier.offline = true
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let model = demoModel()
        let host = NSHostingView(rootView: SettingsPage(tab: tab).frame(width: 560, height: height)
            .environmentObject(model).environmentObject(demoTape(model))
            .environmentObject(UpdateManager(feed: .alphaReplica, currentVersion: ReplicaVersion.string, defaults: nil)))
        host.frame = CGRect(x: 0, y: 0, width: 560, height: height)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        print(url.path)
    }

    nonisolated(unsafe) static var mediaToolsHeight: CGFloat = 640

    static func renderMediaTools(to url: URL) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: MediaToolsSheet())
        host.frame = CGRect(x: 0, y: 0, width: 640, height: Snapshot.mediaToolsHeight)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(2.5))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// `--failed` (with --snapshot): the demo's copy ends not sealed on one destination.
    static var failed = false
    static var reportBuilding = false

    /// `--batch` (with --copy): one batch waiting for Start, one that found a drive gone.
    static var batches = false
    /// `--from-cockpit` (with --copy): invented disks, two of them plugged in.
    static var cockpitCopies = false, cockpitIdle = false
    static func demoCockpitCopies(_ c: CockpitCopies) {
        let disks: [CockpitCopy.Disk] = [
            .init(id: "1", name: "HDD masters", recipient: "Example Films", labels: ["142"], bytes: 812_000_000_000),
            .init(id: "2", name: "HDD masters 2", recipient: "Regional Fund", labels: ["143"], bytes: 640_000_000_000),
            .init(id: "3", name: "SSD broadcaster", recipient: "Second Channel", bytes: 655_000_000_000)]
        let items: [CockpitCopy.Item] = [
            .init(kind: .folder, path: "F/DCP/OV", folder: "DCP", name: "OV", bytes: 180_000_000_000, disks: ["1", "2", "3"]),
            .init(kind: .file, path: "F/PRORES/M.mov", folder: "PRORES", name: "M.mov", bytes: 460_000_000_000, disks: ["1", "2", "3"]),
            .init(kind: .file, path: "F/STEMS/S.zip", folder: "STEMS", name: "S.zip", bytes: 172_000_000_000, disks: ["1"]),
            .init(kind: .file, path: "F/H264/B.mov", folder: "H264", name: "B.mov", bytes: 15_000_000_000, disks: ["3"])]
        func volume(_ n: String, _ free: UInt64) -> MountedVolume {
            MountedVolume(url: URL(fileURLWithPath: "/Volumes/\(n)"), name: n, total: 2_000_000_000_000, available: free, isRemovable: true, isEjectable: true,
                          isInternal: false, isNetwork: false, format: "exFAT")
        }
        c.demo([CockpitCopy(id: "demo", name: "The Example", author: "Alex", source: .init(server: "nas", share: "WORK", root: ""), disks: disks, items: items)],
               volumes: [volume("PRODUCTION", 1_990_000_000_000), volume("FUND", 1_990_000_000_000)], picks: ["1": "/Volumes/PRODUCTION", "2": "/Volumes/FUND"])
    }
    static func demoBatches() -> [PreparedBatch] {
        func one(_ json: String, _ sizes: [(Int, UInt64)], warn: String? = nil) -> PreparedBatch? {
            guard let b = try? Batch(manifest: Data(json.utf8)) else { return nil }
            let jobs = zip(b.jobs, sizes).map { j, s in
                BatchPlan.Job(id: j.id, from: j.from, label: j.label, format: "", files: s.0, bytes: s.1, destinations: [], warnings: j.id == "luts" ? [warn].compactMap { $0 } : [])
            }
            let plan = BatchPlan(ok: true, name: b.name, files: jobs.reduce(0) { $0 + $1.files }, bytes: jobs.reduce(0) { $0 + $1.bytes }, jobs: jobs, problems: [])
            let store = BatchStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("replica-snapshot-batches-\(UUID().uuidString)"))
            defer { try? FileManager.default.removeItem(at: store.root) }
            return (try? store.add(b, plan: plan)).map { PreparedBatch(batch: b, plan: plan, status: $0) }
        }
        let a = one(Batch.example, [(1284, 96_400_000_000), (12, 4_800_000_000), (31, 42_000_000)],
                    warn: "/Volumes/SHUTTLE/PEX/LUTS already holds 1 file of the same name and another size (show.cube…): AlphaReplica never replaces them, and that copy will not be sealed")
        var b = one(#"{"name": "VFX delivery", "jobs": [{"id": "plates", "from": "/Volumes/RAID/PEX/VFX/OUT", "label": "PEX_VFX_0412", "to": "/Volumes/CLIENT_01"}]}"#, [(840, 212_000_000_000)])
        b?.status.problems = [BatchProblem(job: "plates", field: "to", "the volume /Volumes/CLIENT_01 is not mounted")]
        return [a, b].compactMap { $0 }
    }

    static func demoModel() -> OffloadModel {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-demo", isDirectory: true)
        try? FileManager.default.removeItem(at: tmp)
        let raid = tmp.appendingPathComponent("RAID_A"), nas = tmp.appendingPathComponent("rushes"), shuttle = tmp.appendingPathComponent("NAVETTE_01")
        for d in [raid, nas, shuttle] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }

        var s = AppSettings()
        s.project = ProjectInfo(name: "Projet Exemple", shootDay: "DAY04", operatorName: "A. Dupont", cameraLetter: "A", nextCounter: 13)
        s.preset = Preset(name: "Long métrage", algorithms: [.xxh128, .md5], ejectWhenSealed: false)
        s.destinations = [
            DestinationConfig(path: raid.path, name: "RAID_A", kind: .raid),
            DestinationConfig(path: nas.path, name: "NAS · rushes", kind: .nas),
            DestinationConfig(path: shuttle.path, name: "NAVETTE_01", kind: .shuttle, receivesEveryCard: false),
            DestinationConfig(path: "wasabi:cobalt-rushes/PEX", name: "WASABI", kind: .cloud,
                              cloud: CloudDestination(remote: "wasabi", path: "cobalt-rushes/PEX", transfers: 8, bandwidthLimit: "40M")),
        ]
        s.currentProject.destinationIDs = s.destinations.map(\.id)
        // Saved in the demo's own folder, so the project pane shows its file.
        let settingsFolder = tmp.appendingPathComponent("settings", isDirectory: true)
        s.save(to: settingsFolder, previous: nil)
        let m = OffloadModel(settings: s, persist: false, settingsFolder: settingsFolder, journal: nil)
        let ids = s.destinations.map(\.id)
        let cloudID = ids[3]

        // A real sound card, really copied and sealed.
        let card = tmp.appendingPathComponent("F8N_DAY04")
        try? FileManager.default.createDirectory(at: card.appendingPathComponent("FOLDER01"), withIntermediateDirectories: true)
        for i in 1...12 { try? Data(repeating: UInt8(i), count: 400_000 + i).write(to: card.appendingPathComponent(String(format: "FOLDER01/261201_%03d.WAV", i))) }
        let sonyInfo = CardInfo(kind: .sony, media: .camera, formatDescription: "Sony · XAVC / X-OCN", clipCount: 42, reelName: "A012_SXS")
        let arriInfo = CardInfo(kind: .arri, media: .camera, formatDescription: "ARRI · MXF ARRIRAW", clipCount: 18, reelName: "B_0007_1Q2X")
        let soundInfo = CardDetector.detect(root: card)
        m.sources = [
            SourceItem(url: URL(fileURLWithPath: "/Volumes/A012_SXS"), name: "A012_SXS", label: "A012_SXS", info: sonyInfo,
                       usedBytes: 96_400_000_000, capacity: 128_000_000_000, isEjectable: true, isFolder: false, targets: Set(ids.prefix(2)).union([cloudID]), mode: .offload),
            SourceItem(url: URL(fileURLWithPath: "/Volumes/B_0007_1Q2X"), name: "B_0007_1Q2X", label: "B_0007_1Q2X", info: arriInfo,
                       usedBytes: 412_000_000_000, capacity: 1_024_000_000_000, isEjectable: true, isFolder: false, targets: Set(ids.prefix(2)), mode: .offload),
            SourceItem(url: card, name: "F8N_DAY04", label: "F8N_DAY04", info: soundInfo, usedBytes: 4_800_078, capacity: nil,
                       isEjectable: false, isFolder: true, targets: Set(ids.prefix(2)).union([cloudID]), mode: .offload),
        ]
        m.selectedSourceID = m.sources[0].id
        m.unreadableCards = [UnreadableCard(bsdName: "disk11", size: 31_268_536_320, mediaName: "Built In SDXC Reader",
                                            sd: .init(manufacturer: 0x6F, oem: 0x0303, product: "SDABC", serial: 0xAB12CD34, made: "2010-02"), since: Date())]
        let driveInfo = CardInfo(kind: .generic, media: .data, formatDescription: "Drive · 212 clips, 958 WAV", clipCount: 212, reelName: nil)
        let ruleID = UUID()
        m.sources.append(SourceItem(url: URL(fileURLWithPath: "/Volumes/NAVETTE_03"), name: "NAVETTE_03", label: "NAVETTE_03", info: driveInfo,
                                    usedBytes: 1_310_000_000_000, capacity: 2_000_000_000_000, isEjectable: true, isFolder: false,
                                    targets: Set(ids.prefix(2)), mode: .copy, ruleID: ruleID))
        m.sources.append(SourceItem(url: URL(fileURLWithPath: "/Volumes/SHOOT_DRIVE"), name: "SHOOT_DRIVE", label: "SHOOT_DRIVE", info: driveInfo,
                                    usedBytes: 1_700_000_000_000, capacity: 4_000_000_000_000, isEjectable: true, isFolder: false,
                                    targets: [ids[1]], mode: .copy))
        m.settings.rules = [
            WatchRule(id: ruleID, name: "Shuttle drives", trigger: .volumeName("NAVETTE*"), destinationIDs: Array(ids.prefix(2))),
            WatchRule(name: "Grading exports", trigger: .folder(path: "/Volumes/RAID_A/EXPORTS", settleSeconds: 60), destinationIDs: [ids[1]]),
        ]
        m.settings.notifications.ntfyServer = "https://ntfy.example.org"
        m.settings.notifications.ntfyTopic = "dit-exemple"

        var o = s.preset.copyOptions(authors: ["A. Dupont"])
        o.bufferSize = 1 << 20
        let rel = "Projet Exemple/DAY04_261201/SOUND/F8N_DAY04"
        let spec = CopyJobSpec(source: card, destinations: [raid, nas].map { $0.appendingPathComponent(rel) }, options: o)
        let sealed = TransferJob(sourceID: card.path, label: "F8N_DAY04", info: soundInfo, spec: spec, destinationIDs: Array(ids.prefix(2)))
        // `--failed`: something is in the way of one file on the NAS, so the transfer ends NOT SEALED
        // and offers Try again.
        if failed {
            try? FileManager.default.createDirectory(at: nas.appendingPathComponent(rel).appendingPathComponent("FOLDER01/261201_007.WAV.replica-partial"),
                                                     withIntermediateDirectories: true)
        }
        if let r = try? CopyEngine(journal: nil).run(spec) {
            sealed.result = r
            sealed.state = r.isSealed ? .sealed : .failed
            sealed.progress = CopyProgress(phase: .done, totalBytes: r.byteCount, totalFiles: r.fileCount, sourceBytesRead: r.byteCount,
                                           destinationBytes: [r.byteCount, r.byteCount], filesDone: r.fileCount)
            if reportBuilding { sealed.reportBuilding = (7, 21) } else { sealed.certificate = URL(fileURLWithPath: "/tmp/demo.pdf") }
            for t in ["Scanning the source", "Copying and hashing", "Reading every copy back", "Writing ASC MHL",
                      "Sealed · \(r.fileCount) files · \(ByteCount.format(r.byteCount))"] { sealed.append(t) }
        }

        let a = TransferJob(sourceID: "/Volumes/A012_SXS", label: "A012_SXS", info: sonyInfo,
                            spec: CopyJobSpec(source: URL(fileURLWithPath: "/Volumes/A012_SXS"), destinations: [raid, nas], options: o),
                            destinationIDs: Array(ids.prefix(2)))
        a.state = .running; a.phase = .copying; a.startedAt = Date().addingTimeInterval(-58)
        a.progress = CopyProgress(phase: .copying, currentFile: "XDROOT/Clip/A012C029_261201_R3KQ.MXF", totalBytes: 96_400_000_000,
                                  totalFiles: 1284, sourceBytesRead: 65_600_000_000, destinationBytes: [65_600_000_000, 39_500_000_000], filesDone: 873)
        for t in ["Queued: /Volumes/A012_SXS → RAID_A, NAS · rushes", "Scanning the source", "Copying and hashing"] { a.append(t) }

        // Cloud: the sound card's sealed RAID copy is on its way to Wasabi; A012 waits for its drives.
        var co = CloudOptions(copy: o)
        co.transfers = 8
        co.bandwidthLimit = "40M"
        let wasabi = CloudTarget(remote: "wasabi", path: "cobalt-rushes/PEX")
        let up = CloudJob(destinationID: cloudID, name: "WASABI", target: wasabi.appending(rel), options: co)
        up.spec = CloudStageSpec(source: raid.appendingPathComponent(rel), target: up.target, options: co)
        up.state = .running
        up.phase = .uploading
        up.update(CloudProgress(phase: .uploading, totalBytes: 4_800_078, bytes: 2_950_000, totalFiles: 12, filesDone: 7,
                                speed: 38_400_000, current: ["FOLDER01/261201_008.WAV", "FOLDER01/261201_009.WAV"]))
        sealed.cloud = [up]
        sealed.append("☁ WASABI: queued, from RAID_A → wasabi:cobalt-rushes/PEX/\(rel)")
        sealed.append("☁ WASABI: sending, then reading every file back · 8 at a time · limit 40M")
        a.cloud = [CloudJob(destinationID: cloudID, name: "WASABI", target: wasabi.appending("Projet Exemple/DAY04_261201/CAMERA/A012_SXS"), options: co)]

        let b = TransferJob(sourceID: "/Volumes/B_0007_1Q2X", label: "B_0007_1Q2X", info: arriInfo,
                            spec: CopyJobSpec(source: URL(fileURLWithPath: "/Volumes/B_0007_1Q2X"), destinations: [raid, nas], options: o),
                            destinationIDs: Array(ids.prefix(2)))
        b.append("Queued: /Volumes/B_0007_1Q2X → RAID_A, NAS · rushes")
        // Several copies at once: B started beside A once the sound card was sealed.
        b.state = .running; b.phase = .copying; b.startedAt = Date().addingTimeInterval(-720)
        b.progress = CopyProgress(phase: .copying, currentFile: "B_0007C003_261201_R1Q2X.mxf", totalBytes: 501_000_000_000,
                                  totalFiles: 22, sourceBytesRead: 341_000_000_000, destinationBytes: [341_000_000_000, 338_000_000_000], filesDone: 14)
        b.append("Started beside 1 other copy · the source reads 520 MB/s")
        m.throughput[.offload] = demoThroughput()
        m.tuning = "measured: 1 → 410 MB/s · 2 → 790 MB/s · 3 → 935 MB/s"
        m.speedCheck = "NAS takes 1050 MB/s with 4 copies (380 MB/s with one) · RAID_A takes 1400 MB/s with 4 copies (900 MB/s with one) · 3 sources 150–520 MB/s"

        m.jobs = [b, a, sealed]
        m.selectedJobID = a.id
        m.history = [HistoryEntry(id: sealed.id, date: Date(), project: "Projet Exemple", shootDay: "DAY04", card: "F8N_DAY04",
                                  files: 12, bytes: 4_800_078, sealed: true, destinations: spec.destinations.map(\.path),
                                  states: ["sealed", "sealed"], certificate: "/tmp/demo.pdf"),
                     HistoryEntry(id: UUID(), date: Date().addingTimeInterval(-86_400), project: "Projet Exemple", shootDay: "DAY03",
                                  card: "A011_SXS", files: 1190, bytes: 88_200_000_000, sealed: true, destinations: spec.destinations.map(\.path),
                                  states: ["sealed", "sealed"], certificate: "/tmp/demo.pdf"),
                     HistoryEntry(id: UUID(), date: Date().addingTimeInterval(-90_000), project: "Projet Exemple", shootDay: "DAY03",
                                  card: "B006_1Q2X", files: 22, bytes: 501_000_000_000, sealed: false, destinations: spec.destinations.map(\.path),
                                  states: ["sealed", "failed"], certificate: "/tmp/demo.pdf")]
        return m
    }

    /// `--tape-demo spread|duplicate|restore` (with --tape): two drives at work; without it, two idle
    /// drives and a plan (`--writing`: drive 0 part-way through a session).
    static var tapeDemo: String?
    /// `--no-cockpit`: no Cockpit address, as AlphaReplica looks to everyone outside Cobalt.
    static var noCockpit = false

    static func seedCatalogue(_ t: TapeModel) {
        guard let c = t.catalog else { return }
        let TB: UInt64 = 1_000_000_000_000
        for (name, used, origin) in [("ARCLTO8_115", 11 * TB + TB / 3, "canister"), ("ARCLTO8_116", 11 * TB + TB / 10, "canister"),
                                     ("ARCLTO8_117", 2_600_000_000_000, "replica"), ("ARCLTO7_029(ltfs)", 5_900_000_000_000, "canister"),
                                     ("ARCLTO8_090", 10 * TB, "cockpit")] {
            try? c.upsertTape(name, generation: TapeName.generation(name), capacity: TapeName.generation(name).flatMap { LTOGeneration.capacity[$0] } ?? 0, origin: origin)
            try? c.addFiles([TapeCatalog.FileRow(tape: name, path: "Film/MASTER/reel1.mov", size: used, modified: Date(), xxh64: "00ab12cd34ef5678", xxh128: nil)])
        }
        try? c.setLocation("ARCLTO8_115", "Vault A3")
        t.reloadTapes()
    }

    /// A session `seconds` in: every item written at about `rate` MB/s (a dip at each new file, the
    /// first seconds spent mounting), the tape rewound, then read back.
    /// Fifteen minutes of a batch: A012 and the sound card start together, the sound card is sealed in
    /// half a minute, B starts beside A, A reads back at the end.
    static func demoThroughput() -> ThroughputHistory {
        var h = ThroughputHistory()
        let t0 = Date().addingTimeInterval(-900)
        let a = UUID(), snd = UUID(), b = UUID()
        h.begin(job: a, label: "A012_SXS", othersRunning: 0, at: t0)
        h.begin(job: snd, label: "F8N_DAY04", othersRunning: 1, at: t0)
        var ca: UInt64 = 0, cs: UInt64 = 0, cb: UInt64 = 0, va: UInt64 = 0, vs: UInt64 = 0
        func p(_ ph: CopyPhase, _ read: UInt64, _ dest: UInt64 = 0) -> CopyProgress {
            CopyProgress(phase: ph, totalBytes: 1 << 40, totalFiles: 1, sourceBytesRead: read, destinationBytes: [dest], filesDone: 0)
        }
        h.update(job: a, p(.copying, 0)); h.update(job: snd, p(.copying, 0))
        for step in 1...450 {
            let t = Double(step) * 2, wobble = sin(t / 7) * 30e6 + cos(t / 3) * 15e6
            if t <= 840 { ca += UInt64(2 * (420e6 + wobble)); h.update(job: a, p(.copying, ca)) }
            else { if va == 0 { h.update(job: a, p(.verifying, 0)) }; va += UInt64(2 * 760e6); h.update(job: a, p(.verifying, 0, va)) }
            if t <= 20 { cs += UInt64(2 * 150e6); h.update(job: snd, p(.copying, cs)) }
            else if t <= 30 { if vs == 0 { h.update(job: snd, p(.verifying, 0)) }; vs += UInt64(2 * 300e6); h.update(job: snd, p(.verifying, 0, vs)) }
            else if t == 32 { h.finish(job: snd) }
            if t == 180 { h.begin(job: b, label: "B_0007_1Q2X", othersRunning: 1, at: t0.addingTimeInterval(t)); h.update(job: b, p(.copying, 0)) }
            if t > 180 { cb += UInt64(2 * (500e6 - wobble)); h.update(job: b, p(.copying, cb)) }
            h.tick(running: t <= 30 ? 2 : t < 180 ? 1 : 2, at: t0.addingTimeInterval(t))
        }
        h.capacity = 1050e6
        return h
    }

    static func demoProgress(tape: String, items: [TapeSessionProgress.Item], alreadyUsed: UInt64, rate: Double, seconds: Double) -> TapeSessionProgress {
        let t0 = Date().addingTimeInterval(-seconds)
        var s = TapeSessionProgress(tape: tape, items: items, alreadyUsed: alreadyUsed, startedAt: t0)
        func p(_ phase: CopyPhase, _ total: UInt64, _ n: UInt64, file: String) -> CopyProgress {
            CopyProgress(phase: phase, currentFile: file, totalBytes: total, totalFiles: 40, sourceBytesRead: phase == .copying ? n : 0,
                         destinationBytes: [n], filesDone: 0)
        }
        var clock = 0.0
        s.tick(at: t0)
        func run(_ item: TapeSessionProgress.Item, _ phase: CopyPhase, base: Double) -> Bool {
            var done: UInt64 = 0
            while done < item.bytes {
                clock += 2
                if clock > seconds { return false }
                let wobble = sin(clock / 37) * 4 + sin(clock / 11) * 2
                let dip = Int(clock) % 150 < 2 ? 0.35 : 1
                done = min(item.bytes, done + UInt64((base + wobble) * 1e6 * 2 * dip))
                s.update(item: item.name, p(phase, item.bytes, done, file: "\(item.name)/MASTER/reel\(Int(clock) / 150 % 9 + 1).mov"),
                         at: t0.addingTimeInterval(clock))
            }
            s.update(item: item.name, p(.done, item.bytes, item.bytes, file: ""), at: t0.addingTimeInterval(clock))
            return true
        }
        func idle(_ n: Double) { let end = clock + n; while clock < end && clock < seconds { clock += 2; s.tick(at: t0.addingTimeInterval(clock)) } }
        idle(16)                                     // mounting, finding the end of data
        for it in items where !run(it, .copying, base: rate) { return s }
        idle(40)                                     // rewinding to the first item
        for it in items {
            s.update(item: it.name, p(.copying, it.bytes, 0, file: ""), at: t0.addingTimeInterval(clock))
            if !run(it, .verifying, base: rate + 10) { return s }
        }
        return s
    }

    static func demoJob(_ t: TapeModel, kind: TapeJob.Kind, mode: TapeWriteMode, tapes: [String], drives: [String], units: [TapeSession.Unit],
                        isNew: [Bool], rates: [Double], seconds: Double) -> TapeJob {
        let used = tapes.map { n in t.tapes.first { $0.name == n }?.used ?? 0 }
        let job = TapeJob(kind: kind, mode: mode, tapes: tapes, drives: drives, items: units, isNew: isNew, phase: .writing, alreadyUsed: used)
        job.progress = tapes.indices.map { i in
            demoProgress(tape: tapes[i], items: units.map { .init(name: $0.name, bytes: $0.bytes) }, alreadyUsed: used[i], rate: rates[i], seconds: seconds)
        }
        let p = job.progress[0]
        job.phase = p.isReadingBack ? .readingBack : .writing
        job.writeStarted = p.startedAt.addingTimeInterval(16)
        job.currentFile = p.currentFile
        job.filesTotal = 40 * units.count
        job.filesDone = Int(Double(job.filesTotal) * p.fraction * 2) % max(job.filesTotal, 1)
        for i in tapes.indices { job.sealed[i] = units.map(\.name).filter { job.progress[i].finished.contains($0) } }
        for (i, d) in drives.enumerated() {
            t.driveStates[d]?.holds = .tape(tapes[i])
            t.driveStates[d]?.mount = .readWrite
            let r = job.progress[i].rate ?? rates[i] * 1e6
            t.driveStates[d]?.activity = job.progress[i].isReadingBack ? .verifying(bytesPerSecond: r) : .writing(bytesPerSecond: r)
        }
        t.jobs.append(job)
        return job
    }

    /// A library of two LTO-8 drives, the catalogue with written and Canister-imported tapes, Cockpit's
    /// composition, and (`tapeDemo`) sessions at work.
    static func demoTape(_ m: OffloadModel) -> TapeModel {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-demo-\(UUID().uuidString)", isDirectory: true)
        m.settings.tape.driver = "ltfs"     // never started: the drive states are set below
        m.settings.tape.newTapePrefix = "ARCLTO8_"
        m.settings.tape.padDigits = 3
        m.settings.tape.cockpitURL = noCockpit ? "" : "https://cockpit.example.org"
        m.settings.tape.writeMode = tapeDemo == "duplicate" || tapeDemo == "restore" ? "duplicate" : tapeDemo == "spread" ? "spread" : "single"
        let t = TapeModel(app: m, catalogURL: tmp.appendingPathComponent("tapes.sqlite"), openCatalogueNow: true)
        seedCatalogue(t)
        t.setDriveList([TapeDrive(id: "0", model: "LTO-8 HH", serial: "10WT000001"), TapeDrive(id: "1", model: "LTO-8 HH", serial: "10WT000002")])
        t.driveStates["0"]?.holds = .tape("ARCLTO8_117")
        t.driveStates["0"]?.seen = Date()
        t.driveStates["1"]?.holds = .blank
        // `--tape-demo unknown`: drive 1 holds a tape written elsewhere, not in the catalogue (Read its contents).
        if tapeDemo == "unknown" { t.driveStates["1"]?.holds = .tape("ARCLTO8_042"); t.driveStates["1"]?.seen = Date() }
        t.driveStates["1"]?.seen = Date()
        t.preflight = [PreflightCheck(title: "LTFS 2.4.9.1", state: .ok, detail: "shipped with AlphaReplica")]
        let TB: UInt64 = 1_000_000_000_000, GB: UInt64 = 1_000_000_000
        let films = [TapeSession.Unit(name: "Projet Exemple", source: URL(fileURLWithPath: "/Volumes/RAID_A/PEX"), pathOnTape: "ProjetExemple", bytes: 2 * TB + 400 * GB),
                     TapeSession.Unit(name: "Second Projet", source: URL(fileURLWithPath: "/Volumes/NAS_A/SECOND"), pathOnTape: "SecondProjet", bytes: 450 * GB),
                     TapeSession.Unit(name: "Court métrage", source: URL(fileURLWithPath: "/Volumes/NAS_A/COURT"), pathOnTape: "CourtMetrage", bytes: 300 * GB)]
        t.units = films
        t.compositions = [CockpitBridge.Composition(id: "41", name: "Composition #41", author: "Alex", created: Date(), generation: 8, tape: nil,
                                                    items: [.init(name: "Projet Exemple", path: "/Volumes/RAID_A/PEX", bytes: films[0].bytes, pathOnTape: nil)])]
        t.say("Canister: 3 tapes, 4 files, 3 hash lists")
        t.say("Composition “Composition #41” by Alex: 1 items, 2.40 TB")
        switch tapeDemo {
        case "spread":
            let a = demoJob(t, kind: .write, mode: .spread, tapes: ["ARCLTO8_117"], drives: ["0"], units: [films[0]], isNew: [false], rates: [252], seconds: 2900)
            let b = demoJob(t, kind: .write, mode: .spread, tapes: ["ARCLTO8_118"], drives: ["1"], units: [films[1], films[2]], isNew: [true], rates: [247], seconds: 2900)
            t.say("\(t.prefix(a)): 1 film")
            t.say("\(t.prefix(b)): 2 films (new tape)")
            t.say("Drive 1 · ARCLTO8_118 · Formatted (serial 4F1A2B), mounted read-write")
        case "duplicate", "restore":
            t.units = [films[1], films[2]]
            let d = demoJob(t, kind: .duplicate, mode: .duplicate, tapes: ["ARCLTO8_118", "ARCLTO8_119"], drives: ["0", "1"], units: [films[1], films[2]],
                            isNew: [true, true], rates: [255, 249], seconds: 3400)
            t.say("\(t.prefix(d)): 2 films, two copies (new tapes)")
            if tapeDemo == "restore" {
                let r = TapeJob(kind: .restore, mode: .single, tapes: ["ARCLTO8_115"], drives: [],
                                items: [TapeSession.Unit(name: "restore", source: URL(fileURLWithPath: "/Volumes/RAID_A/RESTORE"), pathOnTape: "", bytes: 180 * GB)],
                                isNew: [false], phase: .waiting("Insert ARCLTO8_115 in a free drive"))
                r.restoreFiles = (1...12).map { TapeCatalog.FileRow(tape: "ARCLTO8_115", path: "Film/MASTER/reel\($0).mov", size: 15 * GB, modified: Date(), xxh64: nil, xxh128: nil) }
                r.destination = URL(fileURLWithPath: "/Volumes/RAID_A/RESTORE")
                r.requestedBy = "Cockpit · Alex"
                t.jobs.insert(r, at: 0)
                t.say("Cockpit asks for a restore from ARCLTO8_115: insert it in a free drive.", .warning)
            }
        case "browse", "search", "cockpit":
            // Find & restore: a tape's folders (browse), or a search showing folders once (search).
            var rows: [TapeCatalog.FileRow] = []
            for (film, days) in [("ProjetExemple", 4), ("CourtMetrage", 2)] {
                for d in 1...days {
                    for card in ["A00\(d)_C001", "B00\(d)_C001"] {
                        rows += (1...24).map { TapeCatalog.FileRow(tape: "ARCLTO8_115", path: "\(film)/RUSHES/DAY0\(d)/\(card)/\(card)_\($0).ari", size: 9 * GB, modified: Date(), xxh64: nil, xxh128: nil) }
                    }
                }
                rows += (1...6).map { TapeCatalog.FileRow(tape: "ARCLTO8_115", path: "\(film)/MASTER/reel\($0).mov", size: 48 * GB, modified: Date(), xxh64: nil, xxh128: nil) }
                rows += [TapeCatalog.FileRow(tape: "ARCLTO8_115", path: "\(film)/SON/mix_stereo.wav", size: 2 * GB, modified: Date(), xxh64: nil, xxh128: nil),
                         TapeCatalog.FileRow(tape: "ARCLTO8_115", path: "\(film)/ascmhl/0001_\(film)_2026-11-30.mhl", size: 400_000, modified: Date(), xxh64: nil, xxh128: nil)]
            }
            try? t.catalog?.removeTape("ARCLTO8_115")
            try? t.catalog?.upsertTape("ARCLTO8_115", generation: 8, capacity: LTOGeneration.capacity[8] ?? 0, origin: "canister")
            try? t.catalog?.setLocation("ARCLTO8_115", "Vault A3")
            try? t.catalog?.addFiles(rows)
            t.reloadTapes()
            t.driveStates["1"]?.holds = .ejected("ARCLTO8_116")
            t.trees["ARCLTO8_115"] = TapeTree(tape: "ARCLTO8_115", rows: rows)
            if tapeDemo == "cockpit" {
                // Cockpit consulted live (docs/bridge.md § 1c): its tapes above this Mac's.
                t.cockpitVolumes = [("ARCLTO7_024", 1_874_002, 5_700_000_000_000), ("ARCLTO8_073", 912_330, 11_200_000_000_000),
                                    ("ARCLTO8_101", 48_211, 9_400_000_000_000)].map {
                    .init(name: $0.0, kind: "lto", generation: TapeName.generation($0.0), files: $0.1, bytes: $0.2, fingerprint: "f", catalogued: nil)
                }
                // Nothing asked of a real Cockpit: a list under way is not taken.
                t.cockpitLiveGeneration += 1
                t.cockpitLiveChecking = false
                t.cockpitLiveChecked = Date()
                t.cockpitLiveProblem = nil
                t.cockpitLive = true
                t.applyCockpitVolumes()
            } else if tapeDemo == "browse" {
                t.browseTape = "ARCLTO8_115"
                t.browsePath = "ProjetExemple/RUSHES"
                t.toggle(.init(tape: "ARCLTO8_115", path: "ProjetExemple/RUSHES/DAY02", isFolder: true))
                t.toggle(.init(tape: "ARCLTO8_115", path: "ProjetExemple/RUSHES/DAY03", isFolder: true))
            } else {
                t.query = "RUSHES"
                t.search()
                t.toggle(.init(tape: "ARCLTO8_115", path: "CourtMetrage/RUSHES", isFolder: true))
            }
        default:
            if writing {
                _ = demoJob(t, kind: .write, mode: .single, tapes: ["ARCLTO8_117"], drives: ["0"], units: [films[1], films[2]], isNew: [false], rates: [195], seconds: 3720)
                t.units = [films[0], films[1], films[2]]
            }
        }
        return t
    }
}
