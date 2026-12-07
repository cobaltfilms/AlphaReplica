import AppKit
import SwiftUI
import ReplicaEngine
import ReplicaKit
import ReplicaHash
import ReplicaTape
import ReplicaCloud
import ReplicaUpdate
import ReplicaMHL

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

    static func run(to url: URL, workspace: Workspace, size: CGSize, pane: Int? = nil) {
        Notifier.offline = true
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let model = demoModel()
        if let pane, let mode = workspace.mode { model.paneTab[mode] = pane }
        let tape = demoTape(model)
        let host = NSHostingView(rootView: RootView(workspace: workspace).environmentObject(model).environmentObject(tape)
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

    /// Two LTO-8 drives, a tape in drive 1 (blank, or an LTFS tape with --erase): the drive pane and the Format sheet.
    static func renderTapeDrive(to url: URL, erase: Bool) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Notifier.offline = true
        let m = demoModel()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-demo-drive-\(UUID().uuidString)", isDirectory: true)
        m.settings.tape.driver = "ltfs"
        m.settings.tape.drive = "1"
        let t = TapeModel(app: m, catalogURL: tmp.appendingPathComponent("tapes.sqlite"), openCatalogueNow: true)
        t.drives = [TapeDrive(id: "0", model: "QUANTUM ULTRIUM-HH8", serial: "10WT000001"), TapeDrive(id: "1", model: "QUANTUM ULTRIUM-HH8", serial: "10WT000002")]
        t.loadedTape = erase ? "ARCLTO8_117" : nil
        t.tapeInDrive = true
        t.driveStatus = erase ? "ARCLTO8_117 in drive 1" : "Blank tape in drive 1"
        t.preflight = [PreflightCheck(title: "LTFS 2.4.8.2", state: .ok, detail: "/usr/local/canister/bin/ltfs (installed by Canister)"),
                       PreflightCheck(title: "macFUSE 5.5.0", state: .ok, detail: "installed")]
        let view = HStack(alignment: .top, spacing: 0) {
            DrivePane().frame(width: 320, height: 520)
            FormatTapeSheet().background(Theme.b1)
        }
        .environmentObject(m).environmentObject(t)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 760, height: 520)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        try? FileManager.default.removeItem(at: tmp)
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

    static func renderMediaTools(to url: URL) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: MediaToolsSheet())
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 640)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host
        RunLoop.main.run(until: Date().addingTimeInterval(2.5))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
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
        if let r = try? CopyEngine(journal: nil).run(spec) {
            sealed.result = r
            sealed.state = r.isSealed ? .sealed : .failed
            sealed.progress = CopyProgress(phase: .done, totalBytes: r.byteCount, totalFiles: r.fileCount, sourceBytesRead: r.byteCount,
                                           destinationBytes: [r.byteCount, r.byteCount], filesDone: r.fileCount)
            sealed.certificate = URL(fileURLWithPath: "/tmp/demo.pdf")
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

    /// A simulated library with one written tape and a Canister-style imported one, and a session planned.
    static func demoTape(_ m: OffloadModel) -> TapeModel {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-demo", isDirectory: true)
        m.settings.tape.driver = "simulated"
        m.settings.tape.simulatedLibrary = tmp.appendingPathComponent("library").path
        m.settings.tape.newTapePrefix = "ARCLTO8_"
        m.settings.tape.padDigits = 3
        m.settings.tape.cockpitURL = "https://cockpit.example.org"
        let t = TapeModel(app: m, catalogURL: tmp.appendingPathComponent("tapes.sqlite"), openCatalogueNow: true)
        if let c = t.catalog {
            let TB: UInt64 = 1_000_000_000_000
            for (name, used, origin) in [("ARCLTO8_115", 11 * TB + TB / 3, "canister"), ("ARCLTO8_116", 11 * TB + TB / 10, "canister"),
                                         ("ARCLTO8_117", 2_600_000_000_000, "replica"), ("ARCLTO7_029(ltfs)", 5_900_000_000_000, "canister")] {
                try? c.upsertTape(name, generation: TapeName.generation(name), capacity: TapeName.generation(name).flatMap { LTOGeneration.capacity[$0] } ?? 0, origin: origin)
                try? c.addFiles([TapeCatalog.FileRow(tape: name, path: "Film/MASTER/reel1.mov", size: used, modified: Date(), xxh64: "00ab12cd34ef5678", xxh128: nil)])
            }
            try? c.setLocation("ARCLTO8_115", "Vault A3")
        }
        t.reloadTapes()
        t.loadedTape = "ARCLTO8_117"
        t.driveStatus = "ARCLTO8_117 in drive 0"
        t.preflight = [PreflightCheck(title: "Simulated library", state: .ok, detail: "~/Library/Application Support/AlphaReplica/SimulatedTapes")]
        t.units = [TapeSession.Unit(name: "Projet Exemple", source: URL(fileURLWithPath: "/Volumes/RAID_A/PEX"), pathOnTape: "ProjetExemple", bytes: 6_800_000_000_000),
                   TapeSession.Unit(name: "Second Projet", source: URL(fileURLWithPath: "/Volumes/NAS_A/SECOND"), pathOnTape: "SecondProjet", bytes: 2_100_000_000_000),
                   TapeSession.Unit(name: "Court métrage", source: URL(fileURLWithPath: "/Volumes/NAS_A/COURT"), pathOnTape: "CourtMetrage", bytes: 1_500_000_000_000)]
        t.compositions = [CockpitBridge.Composition(id: "41", name: "Composition #41", author: "Alex", created: Date(), generation: 8, tape: nil,
                                                    items: [.init(name: "Projet Exemple", path: "/Volumes/RAID_A/PEX", bytes: 6_800_000_000_000, pathOnTape: nil)])]
        t.say("Canister: 3 tapes, 4 files, 3 hash lists")
        t.say("Composition “Composition #41” by Alex: 1 items, 6.80 TB")
        if writing, let a = t.writableNow {
            // A session an hour in: both items written at about 195 MB/s (a dip at each new file, the
            // first seconds spent mounting), the tape rewound, the first item being read back.
            let names = t.units.filter { a.units.contains($0.name) }.map(\.name)
            let sizes: [UInt64] = [300_000_000_000, 250_000_000_000]
            let items = zip(names.isEmpty ? ["Film A", "Film B"] : names + ["Film B"], sizes).map { TapeSessionProgress.Item(name: $0, bytes: $1) }
            let t0 = Date().addingTimeInterval(-3720)
            var s = TapeSessionProgress(tape: a.tape, items: items, alreadyUsed: t.tapes.first { $0.name == a.tape }?.used ?? 0, startedAt: t0)
            func p(_ phase: CopyPhase, _ total: UInt64, _ n: UInt64, file: String) -> CopyProgress {
                CopyProgress(phase: phase, currentFile: file, totalBytes: total, totalFiles: 40, sourceBytesRead: phase == .copying ? n : 0,
                             destinationBytes: [n], filesDone: 0)
            }
            var clock = 0.0
            s.tick(at: t0)
            func run(_ item: TapeSessionProgress.Item, _ phase: CopyPhase, base: Double, until limit: Double? = nil) {
                var done: UInt64 = 0
                while done < item.bytes {
                    clock += 2
                    if let limit, clock > limit { return }
                    let wobble = sin(clock / 37) * 4 + sin(clock / 11) * 2
                    let dip = Int(clock) % 150 < 2 ? 0.35 : 1
                    done = min(item.bytes, done + UInt64((base + wobble) * 1e6 * 2 * dip))
                    s.update(item: item.name, p(phase, item.bytes, done, file: "\(item.name)/MASTER/reel\(Int(clock) / 150 % 9 + 1).mov"),
                             at: t0.addingTimeInterval(clock))
                }
                s.update(item: item.name, p(.done, item.bytes, item.bytes, file: ""), at: t0.addingTimeInterval(clock))
            }
            func idle(_ seconds: Double) { let end = clock + seconds; while clock < end { clock += 2; s.tick(at: t0.addingTimeInterval(clock)) } }
            idle(16)                                     // mounting, finding the end of data
            for it in items { run(it, .copying, base: 195) }
            idle(40)                                     // rewinding to the first item
            s.update(item: items[0].name, p(.copying, items[0].bytes, 0, file: ""), at: t0.addingTimeInterval(clock))
            run(items[0], .verifying, base: 205, until: 3720)
            t.sessionProgress = s
            t.busy = "Writing \(a.tape)"
        }
        return t
    }
}
