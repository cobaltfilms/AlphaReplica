import AppKit
import ReplicaKit
import ReplicaSync
import ReplicaMHL
import ReplicaEngine
import ReplicaBatch
import ReplicaMedia
import ReplicaCloud
import ReplicaTape
import ReplicaCockpit
import ReplicaHash
import SQLite3

/// `AlphaReplica --selftest`: drives the real model end to end — source,
/// destinations, Start, queue, engine, certificate, history — on a generated
/// card in a temporary folder, without touching the user's settings.
@MainActor
enum SelfTest {
    /// `--selftest-cockpit-copies`: that part alone, in a few seconds.
    static func runCockpitCopies() -> Int32 {
        _ = NSApplication.shared
        Notifier.offline = true
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let ok = cockpitCopyFlow(tmp: tmp) { good, what in print("\(good ? "✓" : "✗") \(what)"); return good }
        print(ok ? "selftest passed" : "selftest FAILED")
        return ok ? 0 : 1
    }

    static func run() -> Int32 {
        _ = NSApplication.shared
        Notifier.offline = true   // nothing leaves this Mac, and the keychain is not touched
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let card = tmp.appendingPathComponent("A001_C007")
        let raid = tmp.appendingPathComponent("RAID"), nas = tmp.appendingPathComponent("NAS")
        do {
            try FileManager.default.createDirectory(at: card.appendingPathComponent("XDROOT/Clip"), withIntermediateDirectories: true)
            for d in [raid, nas] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
            for i in 1...5 { try Data((0..<(3_000_000 + i)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ i) })
                .write(to: card.appendingPathComponent("XDROOT/Clip/A001C00\(i)_261201_R3KQ.MXF")) }
        } catch { print("✗ setup: \(error)"); return 1 }

        var s = AppSettings()
        s.project = ProjectInfo(name: "Selftest", shootDay: "DAY01", operatorName: "CI")
        s.preset.algorithms = [.xxh128, .md5]
        let m = OffloadModel(settings: s, persist: false, journal: try? Journal(url: tmp.appendingPathComponent("journal.sqlite")))
        m.reportsFolder = tmp.appendingPathComponent("Reports")
        m.addDestination(raid, kind: .raid)
        m.addDestination(nas, kind: .nas)
        m.addSourceFolder(card, mode: .offload)
        func check(_ ok: Bool, _ what: String) -> Bool { print(ok ? "✓ \(what)" : "✗ \(what)"); return ok }
        var ok = true
        ok = check(m.sources.count == 1 && m.sources[0].info.kind == .sony, "card detected as Sony") && ok
        ok = check(m.sources[0].targets.count == 2, "card linked to both destinations") && ok
        ok = check(m.pendingSources(.offload).count == 1, "one transfer pending") && ok
        // The same folder added again in COPY moves there (it used to be ignored without a word), and back.
        m.addSourceFolder(card, mode: .copy)
        ok = check(m.sources.count == 1 && m.sources[0].mode == .copy && m.selectedSourceID == card.path,
                   "a source added again in COPY moves to COPY") && ok
        m.addSourceFolder(card, mode: .offload)
        ok = check(m.sources.count == 1 && m.sources[0].mode == .offload, "and back to OFFLOAD") && ok

        m.startPending(.offload)
        let deadline = Date().addingTimeInterval(60)
        while m.jobs.contains(where: \.isActive) && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

        let job = m.jobs.first
        ok = check(job?.state == .sealed, "job sealed (\(job?.state.rawValue ?? "none"))") && ok
        let rel = "Selftest/DAY01_\(FolderTemplate.format(ShootDate.date(for: Date(), rolloverHour: 4), "yyMMdd"))/CAMERA/A001_C007"
        for d in [raid, nas] {
            let dest = d.appendingPathComponent(rel)
            let v = try? MHLVerifier.verify(root: dest)
            ok = check(v?.isClean == true && v?.verified.count == 5, "\(d.lastPathComponent)/\(rel) verifies against its MHL") && ok
        }
        // Shoot cards get a picture report, built in the background after the seal.
        wait(m, seconds: 60) { job?.certificate != nil }
        ok = check(job?.certificate.map { FileManager.default.fileExists(atPath: $0.path) } == true, "certificate PDF written (with picture report)") && ok
        ok = check(m.history.first?.certificate != nil, "history points at the certificate") && ok
        ok = check(m.history.first?.sealed == true, "history entry recorded") && ok
        ok = check(m.isSealed(m.sources[0]) && m.status(of: m.sources[0]).0 == "Sealed", "card shows Sealed") && ok
        ok = check(m.pendingSources().isEmpty, "nothing left to start") && ok
        ok = check(job?.certificate?.path.hasPrefix(tmp.path) == true, "certificate stayed in the test folder") && ok
        // A copy of the report goes into each destination's shoot-day folder, beside the card folders.
        if let pdf = job?.certificate {
            let day = (rel as NSString).deletingLastPathComponent.components(separatedBy: "/").dropLast().joined(separator: "/")
            let copies = [raid, nas].map { $0.appendingPathComponent(day).appendingPathComponent(pdf.lastPathComponent) }
            wait(m, seconds: 30) { copies.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } }
            ok = check(copies.allSatisfy { (try? Data(contentsOf: $0)) == (try? Data(contentsOf: pdf)) },
                       "report copied into \(day)/ on both destinations") && ok
            for d in [raid, nas] {
                let v = try? MHLVerifier.verify(root: d.appendingPathComponent(rel))
                ok = check(v?.isClean == true && v?.verified.count == 5, "\(d.lastPathComponent): the card's MHL is still clean beside the report") && ok
            }
        }
        // A healthy card reads the same twice; a failing one is recorded and named when it comes back.
        if let job, let h = job.result?.sourceHealth {
            ok = check(h.verdict == .good && h.spotChecks > 0 && !h.fullyReread, "the card read the same twice (\(h.spotChecks) windows)") && ok
            let id = CardIdentity(volumeUUID: "SELFTEST-\(UUID().uuidString)", capacity: 1)
            m.sources[0].identity = id
            job.cardIdentity = id
            var bad = SourceHealth()
            bad.filesReadDifferently = ["A001C007_PROXY.MP4"]
            m.noteSourceHealth(job, bad)
            ok = check(m.failingCards.match(id)?.verdict == .unreliable && m.status(of: m.sources[0]).0 == "Sealed · failing card",
                       "a failing card is recorded and labelled") && ok
            ok = check(!FileManager.default.fileExists(atPath: AppSettings.folder.appendingPathComponent(FailingCards.fileName).path)
                       || (try? String(contentsOf: AppSettings.folder.appendingPathComponent(FailingCards.fileName), encoding: .utf8))?.contains("SELFTEST-") != true,
                       "the record stayed in memory (nothing written to the real settings)") && ok
            m.failingCards = FailingCards()
            m.sources[0].identity = nil
        }
        ok = automation(tmp: tmp, check: check) && ok
        ok = tryAgainFlow(tmp: tmp, check: check) && ok
        ok = batchFlow(tmp: tmp, check: check) && ok
        ok = cockpitCopyFlow(tmp: tmp, check: check) && ok
        ok = syncFlow(tmp: tmp, check: check) && ok
        ok = tapeFlow(tmp: tmp, check: check) && ok
        ok = cockpitLiveFlow(tmp: tmp, check: check) && ok
        ok = hdeFlow(tmp: tmp, check: check) && ok
        ok = hdeOffloadFlow(tmp: tmp, check: check) && ok
        ok = cloudFlow(tmp: tmp, check: check) && ok
        print(ok ? "selftest passed" : "selftest FAILED")
        return ok ? 0 : 1
    }

    /// A copy that ends not sealed because one file could not be written (here: something in the way
    /// of that file on the destination) offers Try again: the file is copied, only it is read back, the
    /// destination is sealed. And after the app was quit, Start on the same source goes on from that
    /// copy instead of reading everything again.
    static func tryAgainFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let fm = FileManager.default
        let drive = tmp.appendingPathComponent("DRIVE_07"), nas = tmp.appendingPathComponent("NAS3")
        try? fm.createDirectory(at: drive.appendingPathComponent("FILM"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: nas, withIntermediateDirectories: true)
        for i in 1...4 { try? Data(repeating: UInt8(i), count: 400_000 + i).write(to: drive.appendingPathComponent("FILM/reel\(i).mov")) }
        let journalURL = tmp.appendingPathComponent("journal3.sqlite")
        func model() -> OffloadModel {
            var s = AppSettings()
            s.project.name = "Selftest"
            let m = OffloadModel(settings: s, persist: false, journal: try? Journal(url: journalURL))
            m.reportsFolder = tmp.appendingPathComponent("Reports3")
            m.addDestination(nas, kind: .nas)
            m.addSourceFolder(drive, mode: .copy)
            return m
        }
        // Something in the way of one file: it cannot be created there, and waiting does not help.
        func block(_ name: String) -> URL {
            let u = nas.appendingPathComponent("DRIVE_07/FILM/\(name).replica-partial", isDirectory: true)
            try? fm.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }

        let m = model()
        var inTheWay = block("reel3.mov")
        m.startPending(.copy)
        wait(m, seconds: 30) { !m.jobs.contains(where: \.isActive) }
        guard let failed = m.jobs.first else { return check(false, "a copy with one file that cannot be written ran") }
        ok = check(failed.state == .failed && failed.result?.destinations.first?.failures.map(\.path) == ["FILM/reel3.mov"],
                   "one file that cannot be written: the copy is not sealed (\(failed.state.rawValue))") && ok
        ok = check(m.canTryAgain(failed) && failed.log.contains { $0.text.hasPrefix("Try again copies the file that failed") },
                   "a copy that is not sealed offers Try again") && ok
        try? fm.removeItem(at: inTheWay)
        m.resume(failed)
        wait(m, seconds: 30) { !m.jobs.contains(where: \.isActive) }
        let again = m.jobs.first
        ok = check(again?.state == .sealed && again?.spec.id == failed.spec.id && again?.result?.destinations.first?.verifiedEarlier == 3,
                   "Try again copies the file that failed, reads back only that one and seals (\(again?.state.rawValue ?? "none"), \(again?.result?.destinations.first?.verifiedEarlier ?? -1) not read again)") && ok
        let v = try? MHLVerifier.verify(root: nas.appendingPathComponent("DRIVE_07"))
        ok = check(v?.isClean == true && v?.verified.count == 4, "the copy verifies against its MHL (4 files)") && ok

        // The app quit after a failed copy: Start on the same drive goes on from it.
        try? Data(repeating: 9, count: 300_000).write(to: drive.appendingPathComponent("FILM/reel5.mov"))
        try? Data(repeating: 8, count: 300_000).write(to: drive.appendingPathComponent("FILM/reel6.mov"))
        let m2 = model()
        inTheWay = block("reel6.mov")
        m2.startPending(.copy)
        wait(m2, seconds: 30) { !m2.jobs.contains(where: \.isActive) }
        let before = m2.jobs.first
        ok = check(before?.state == .failed, "after a restart, a second copy fails on one new file (\(before?.state.rawValue ?? "none"))") && ok
        try? fm.removeItem(at: inTheWay)
        let m3 = model()
        m3.startPending(.copy)
        wait(m3, seconds: 30) { !m3.jobs.contains(where: \.isActive) }
        let after = m3.jobs.first
        ok = check(after?.spec.id == before?.spec.id && after?.log.contains { $0.text.hasPrefix("Goes on from the copy that failed") } == true,
                   "after the app was quit, Start goes on from the copy that failed") && ok
        ok = check(after?.state == .sealed && after?.result?.destinations.first?.verifiedEarlier == 1
                   && after?.result?.destinations.first?.unchanged == 4,
                   "it copies what failed and reads back only that (\(after?.state.rawValue ?? "none"), \(after?.result?.destinations.first?.verifiedEarlier ?? -1) not read again, \(after?.result?.destinations.first?.unchanged ?? -1) sealed before)") && ok
        let v2 = try? MHLVerifier.verify(root: nas.appendingPathComponent("DRIVE_07"))
        ok = check(v2?.isClean == true && v2?.verified.count == 6, "the copy verifies against its MHL (6 files)") && ok
        return ok
    }

    /// Cloud destinations through rclone's local backend (a folder stands in for the cloud; the
    /// accounts file is a throwaway one, so the keychain is not touched): the card goes to the RAID,
    /// the cloud copy is sent from the sealed RAID copy and sealed there; a card linked only to the
    /// cloud is hashed and sent from itself.
    static func cloudFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        guard let exe = Rclone.locate() else { print("– cloud: rclone not found (scripts/fetch-rclone.sh), skipped"); return true }
        var ok = true
        let fm = FileManager.default
        let root = tmp.appendingPathComponent("cloudflow")
        let card = root.appendingPathComponent("B002_SXS"), raid = root.appendingPathComponent("RAID"), cloud = root.appendingPathComponent("CLOUD")
        do {
            try fm.createDirectory(at: card.appendingPathComponent("XDROOT/Clip"), withIntermediateDirectories: true)
            try fm.createDirectory(at: raid, withIntermediateDirectories: true)
            for i in 1...3 { try Data((0..<(1_500_000 + i)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ i) })
                .write(to: card.appendingPathComponent("XDROOT/Clip/B002C00\(i).MXF")) }
        } catch { return check(false, "cloud setup: \(error)") }

        // A cloud destination whose details are unreadable stays a cloud destination, never a local folder.
        let odd = #"{"destinations":[{"id":"0B2C1B53-2C6E-4A51-9C3B-1F0E5C6A7B10","kind":"cloud","name":"W","path":"wasabi:bucket","cloud":{"remote":7}}]}"#
        let oddFolder = root.appendingPathComponent("settings-cloud", isDirectory: true)
        try? fm.createDirectory(at: oddFolder, withIntermediateDirectories: true)
        try? Data(odd.utf8).write(to: AppSettings.legacyURL(in: oddFolder))
        let oddSettings = AppSettings.load(from: oddFolder)
        ok = check(oddSettings.destinations.first?.isCloud == true && oddSettings.destinations.first?.cloud?.target.problem != nil,
                   "an unreadable cloud destination stays a cloud destination that refuses to run") && ok

        var s = AppSettings()
        s.project = ProjectInfo(name: "Cloudtest", shootDay: "DAY02", operatorName: "CI")
        let m = OffloadModel(settings: s, persist: false, journal: try? Journal(url: root.appendingPathComponent("journal.sqlite")))
        m.reportsFolder = root.appendingPathComponent("Reports")
        m.rclone.override = Rclone(executable: exe, config: RcloneConfig(url: root.appendingPathComponent("rclone.conf"), password: nil))
        m.addDestination(raid, kind: .raid)
        let cd = m.addCloudDestination(remote: "", path: cloud.path, name: "CLOUD")
        ok = check(cd?.isCloud == true && m.settings.destinations.count == 2, "cloud destination added") && ok
        m.addSourceFolder(card, mode: .offload)
        ok = check(m.sources.first?.targets.count == 2, "card linked to the RAID and the cloud") && ok
        m.startPending(.offload)
        wait(m, seconds: 120) { !m.jobs.contains { $0.isActive || $0.cloud.contains(where: \.isActive) } }
        let job = m.jobs.first
        let up = job?.cloud.first
        ok = check(job?.state == .sealed && job?.destinationIDs.count == 1, "card sealed on the RAID (\(job?.state.rawValue ?? "none"))") && ok
        ok = check(up?.state == .sealed, "cloud copy sealed (\(up?.state.rawValue ?? "none") \(up?.note ?? up?.result?.failures.first?.description ?? ""))") && ok
        ok = check(up?.spec?.source.path.hasPrefix(raid.path) == true, "cloud copy sent from the sealed RAID copy, not the card") && ok
        if let t = up?.target {
            let folder = URL(fileURLWithPath: t.path)
            let v = try? MHLVerifier.verify(root: folder)
            ok = check(v?.isClean == true && v?.verified.count == 3, "cloud folder verifies against its MHL") && ok
            ok = check((try? MHLHistory.load(root: folder))?.generations.count == 2, "cloud history continues the RAID's (2 generations)") && ok
        }
        ok = check(up?.certificate.map { fm.fileExists(atPath: $0.path) } == true, "cloud certificate written") && ok
        ok = check(m.history.first?.destinations.count == 2 && m.history.first?.states == ["sealed", "sealed"], "history lists the RAID and the cloud") && ok
        ok = check(m.sources.first.map(m.isSealed) == true, "card safe to eject") && ok

        // Only the cloud: the card itself is hashed and sent.
        let card2 = root.appendingPathComponent("SND_003")
        try? fm.createDirectory(at: card2, withIntermediateDirectories: true)
        try? Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 3) }).write(to: card2.appendingPathComponent("T001.WAV"))
        m.addSourceFolder(card2, mode: .copy)
        if let i = m.sources.firstIndex(where: { $0.url.path == card2.path }), let cid = cd?.id { m.sources[i].targets = [cid] }
        m.startPending(.copy)
        wait(m, seconds: 120) { !m.jobs.contains { $0.isActive || $0.cloud.contains(where: \.isActive) } }
        let only = m.jobs.first { $0.sourceID == card2.path }
        ok = check(only?.state == .sealed && only?.cloud.first?.state == .sealed,
                   "a folder sent only to the cloud is sealed there (\(only?.state.rawValue ?? "none"))") && ok
        ok = check(fm.fileExists(atPath: cloud.appendingPathComponent("SND_003/T001.WAV").path), "it landed under its own name") && ok
        return ok
    }

    /// Projects: OFFLOAD's destinations are the open project's, a new project starts at DAY01 with its own,
    /// switching relinks waiting cards and keeps each project's settings; COPY sees every destination.
    static func projects(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let folder = tmp.appendingPathComponent("projects-settings", isDirectory: true)
        let raid = tmp.appendingPathComponent("P_RAID"), nas = tmp.appendingPathComponent("P_NAS"), card = tmp.appendingPathComponent("P_CARD")
        for d in [raid, nas, card] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try? Data("x".utf8).write(to: card.appendingPathComponent("clip.mov"))
        let m = OffloadModel(persist: false, settingsFolder: folder, journal: nil)
        m.settings.project.name = "FIRST"
        m.settings.project.shootDay = "DAY07"
        m.settings.preset.algorithms = [.md5]
        m.addDestination(raid, kind: .raid)
        let first = m.settings.currentProject.id
        m.newProject(name: "SECOND", likeCurrent: false)
        m.addDestination(nas, kind: .nas)
        m.addDestination(raid, kind: .raid, toProject: false)                 // COPY's Add: stays out of the project
        ok = check(m.settings.project.name == "SECOND" && m.settings.project.shootDay == "DAY01" && m.settings.project.nextCounter == 1
                   && m.settings.destinations(for: .offload).map(\.path) == [nas.path] && m.settings.destinations(for: .copy).count == 2,
                   "a new project has its own destinations; COPY sees every one") && ok
        m.addSourceFolder(card, mode: .offload)
        ok = check(m.sources.first?.targets == Set(m.settings.destinations(for: .offload).map(\.id)), "a card goes to the project's destinations") && ok
        m.openProject(first)
        ok = check(m.settings.project.name == "FIRST" && m.settings.project.shootDay == "DAY07" && m.settings.preset.algorithms == [.md5]
                   && m.sources.first?.targets == Set([m.settings.destinations.first { $0.path == raid.path }!.id]),
                   "opening a project brings back its settings and relinks the waiting card") && ok
        let list = m.projectList()
        ok = check(list.count == 2 && list.first?.name == "FIRST", "both projects are listed, the one just opened first") && ok
        let reread = AppSettings.load(from: folder)
        ok = check(reread.currentProject.id == first && reread.destinations.count == 2, "the open project is the one the app reopens") && ok
        m.removeFromProject(m.settings.destinations(for: .offload)[0])
        ok = check(m.settings.destinations(for: .offload).isEmpty && m.settings.destinations.count == 2 && m.sources.first?.targets.isEmpty == true,
                   "removing a destination from a project keeps it for COPY") && ok
        ok = check(projectFiles(m, folder: folder, tmp: tmp, check: check), "project files") && ok
        return ok
    }

    /// `.arproj` files: named after the project and renamed with it, a copy of its destinations inside,
    /// 0.2.x's `<id>.json` migrated, and a file from another Mac imported with its destinations.
    static func projectFiles(_ m: OffloadModel, folder: URL, tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let fm = FileManager.default
        let dir = AppSettings.projectsFolder(in: folder)
        func names(_ d: URL) -> Set<String> { Set(ProjectStore.files(in: d).map(\.lastPathComponent)) }
        let first = m.settings.currentProject.id
        ok = check(names(dir) == ["FIRST.arproj", "SECOND.arproj"]
                   && (try? fm.contentsOfDirectory(atPath: dir.path))?.contains { $0.hasSuffix(".json") } == false,
                   "each project is saved as <name>.arproj (\(names(dir).sorted()))") && ok
        m.settings.project.name = "FIRST/B: day"
        ok = check(names(dir) == ["FIRST-B- day.arproj", "SECOND.arproj"], "renaming the project renames its file (\(names(dir).sorted()))") && ok
        m.settings.project.name = "SECOND"
        ok = check(names(dir) == ["SECOND 2.arproj", "SECOND.arproj"] && m.projectList().count == 2,
                   "a second project of the same name gets its own file (\(names(dir).sorted()))") && ok
        m.settings.project.name = "FIRST"
        ok = check(names(dir) == ["FIRST.arproj", "SECOND.arproj"], "and gets its name back") && ok
        ok = check(ProjectStore.baseName(for: " .hidden ") == "hidden" && ProjectStore.baseName(for: "") == "Project"
                   && ProjectStore.baseName(for: "A\u{0}B") == "AB" && ProjectStore.baseName(for: String(repeating: "x", count: 200)).count == 80,
                   "file names are never hidden, empty or endless") && ok

        // The file carries the destinations the project uses.
        let raid = m.settings.destinations.first { $0.path.hasSuffix("P_RAID") }!
        m.addToProject(raid)
        let nas2 = tmp.appendingPathComponent("P_NAS2")
        try? fm.createDirectory(at: nas2, withIntermediateDirectories: true)
        m.addDestination(nas2, kind: .nas)
        let saved = AppSettings.projectURL(first, in: folder).flatMap(ProjectFile.read)
        ok = check(saved?.destinations.map(\.path) == [raid.path, nas2.path] && saved?.project == m.settings.currentProject,
                   "the project file carries a copy of its destinations") && ok

        // 0.2.x: Projects/<id>.json becomes <name>.arproj; an unreadable one is left alone.
        let old = tmp.appendingPathComponent("projects-json", isDirectory: true)
        let oldDir = AppSettings.projectsFolder(in: old)
        try? fm.createDirectory(at: oldDir, withIntermediateDirectories: true)
        let dest = DestinationConfig(path: "/Volumes/OLD_RAID", name: "OLD_RAID", kind: .raid)
        var oldProject = Project(info: ProjectInfo(name: "OLD", shootDay: "DAY09"), destinationIDs: [dest.id])
        oldProject.preset.algorithms = [.md5]
        var prefs = Preferences(); prefs.currentProjectID = oldProject.id
        _ = AppSettings.write(prefs, to: AppSettings.preferencesURL(in: old))
        _ = AppSettings.write([dest], to: AppSettings.destinationsURL(in: old))
        _ = AppSettings.write(oldProject, to: oldDir.appendingPathComponent("\(oldProject.id.uuidString).json"))
        let broken = oldDir.appendingPathComponent("\(UUID().uuidString).json")
        try? Data("{not json".utf8).write(to: broken)
        let reloaded = AppSettings.load(from: old)
        let migratedFile = oldDir.appendingPathComponent("OLD.arproj")
        ok = check(reloaded.currentProject == oldProject && fm.fileExists(atPath: migratedFile.path)
                   && !fm.fileExists(atPath: oldDir.appendingPathComponent("\(oldProject.id.uuidString).json").path)
                   && fm.fileExists(atPath: broken.path) && ProjectFile.read(migratedFile)?.destinations.map(\.path) == ["/Volumes/OLD_RAID"],
                   "a project saved by 0.2.x as <id>.json becomes OLD.arproj, with nothing lost") && ok

        // Another Mac: the same RAID under another id, no NAS2. The project comes in, RAID matched by its folder,
        // NAS2 added; the same file again changes nothing; a changed one asks; Keep Both adds a second one.
        let exported = tmp.appendingPathComponent("export/FIRST.arproj")
        m.exportProject(to: exported)
        let other = tmp.appendingPathComponent("projects-other-mac", isDirectory: true)
        let m2 = OffloadModel(persist: false, settingsFolder: other, journal: nil)
        let raid2 = m2.addDestination(URL(fileURLWithPath: raid.path), kind: .raid)!
        m2.openProjectFile(exported)
        ok = check(m2.settings.project.name == "FIRST" && m2.settings.currentProject.id == first
                   && Set(m2.settings.destinations(for: .offload).map(\.path)) == [raid.path, nas2.path]
                   && m2.settings.currentProject.destinationIDs.contains(raid2.id) && m2.settings.destinations.count == 2
                   && m2.lastError?.contains("P_NAS2") == true && names(AppSettings.projectsFolder(in: other)).contains("FIRST.arproj"),
                   "a project from another Mac is added, its destinations matched by folder or added") && ok
        m2.lastError = nil
        m2.openProjectFile(exported)
        ok = check(m2.projectImport == nil && m2.lastError == nil, "the same file again just opens the project") && ok
        m.settings.project.shootDay = "DAY12"
        m.exportProject(to: exported)
        m2.openProjectFile(exported)
        if let i = m2.projectImport { m2.resolveProjectImport(i, replace: true) }
        ok = check(m2.settings.project.shootDay == "DAY12" && m2.settings.currentProject.id == first
                   && names(AppSettings.projectsFolder(in: other)).filter { $0.hasPrefix("FIRST") } == ["FIRST.arproj"],
                   "a changed file asks, and Replace takes it") && ok
        m.settings.project.shootDay = "DAY13"
        m.exportProject(to: exported)
        m2.openProjectFile(exported)
        if let i = m2.projectImport { m2.resolveProjectImport(i, replace: false) }
        ok = check(m2.settings.project.shootDay == "DAY13" && m2.settings.currentProject.id != first
                   && names(AppSettings.projectsFolder(in: other)).isSuperset(of: ["FIRST.arproj", "FIRST 2.arproj"]),
                   "Keep Both adds a second project of the same name") && ok
        m2.lastError = nil
        m2.openProjectFile(AppSettings.preferencesURL(in: other))
        ok = check(m2.lastError?.contains("not an AlphaReplica project") == true && ProjectFile.read(AppSettings.destinationsURL(in: other)) == nil,
                   "a file that is not a project is refused") && ok
        // One of this Mac's own files opens that project.
        m.openProjectFile(dir.appendingPathComponent("SECOND.arproj"))
        ok = check(m.settings.project.name == "SECOND", "double-clicking one of this Mac's projects opens it") && ok
        return ok
    }

    static func wait(_ m: OffloadModel, seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// SYNC: compare, decide, sync, a removal decided and put back from the archive, a run by itself when
    /// files change, a time that comes due, and one stopped by a side that is not there.
    static func syncFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let fm = FileManager.default, root = tmp.appendingPathComponent("sync"), a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        func put(_ side: URL, _ path: String, _ text: String, _ age: TimeInterval = 5000) {
            let u = side.appendingPathComponent(path)
            try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: u)
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: u.path)
        }
        func text(_ side: URL, _ path: String) -> String? { try? String(contentsOf: side.appendingPathComponent(path), encoding: .utf8) }
        let film = String(repeating: "the same film, big enough to tell. ", count: 60_000)
        put(a, "Films/Salt Harbor (1999)/film.mov", film); put(b, "Films/Salt Harbour (1999)/film.mov", film)
        put(a, "Films/Salt Harbor (1999)/film.srt", "subtitles, only on A")
        put(b, "Films/Low Tide/tide.mov", "only on B")
        put(a, "notes.txt", "from A"); put(b, "notes.txt", "from B, longer")
        let m = OffloadModel(settings: AppSettings(), persist: false, journal: nil)
        let s = SyncModel(app: m, store: SyncStore(root: root.appendingPathComponent("syncs")))
        s.add(a: a.path, b: b.path)
        guard let id = s.task?.id else { return check(false, "a sync is added") }
        func idle() { wait(m, seconds: 30) { s.state(id).work == nil && s.queue.isEmpty } }
        ok = check(s.task?.name == "A and B" && s.task?.schedule.enabled == false && s.state(id).there == (true, true), "a sync is added from two folders, and runs only by hand") && ok
        s.compare(id); idle()
        guard let sheet = s.state(id).sheet, let q = sheet.groups(.questions, "").first?.lines else { return check(false, "SYNC compares: \(s.state(id).message ?? "")") }
        ok = check(sheet.toDecide == 1 && sheet.groups(.places, "").count == 1 && sheet.groups(.copiesToA, "").count == 1 && sheet.groups(.copiesToB, "").count == 1 && text(b, "Films/Low Tide/tide.mov") != nil && text(a, "Films/Low Tide/tide.mov") == nil,
                   "SYNC compares and writes nothing: two copies, one film recognised under two folder names, one question") && ok
        let found = sheet.groups(.all, "low tide; NOTES.txt ;").flatMap(\.lines), some = sheet.groups(.copiesToA, "low tide; notes").flatMap(\.lines)
        s.pick(found, id); s.pick(some, id)
        let one = s.state(id).sheet?.picked
        s.pick(found, id); s.choose("Skip", s.state(id).sheet?.picked.sorted() ?? [], id)
        let two = s.state(id).sheet
        ok = check(found.count == 2 && some.count == 1 && one == Set(q) && two?.picked == Set(found) && two?.pickedChoices.first { $0.title == "Skip" }?.count == 1
                   && two?.choice(some[0]).title == "Skip" && two?.toDecide == 1, "several names found at once, lines ticked and set together, only those that take the choice") && ok
        s.choose("Copy to A", some, id); s.unpick(id)
        ok = check(s.state(id).sheet?.picked.isEmpty == true && s.state(id).sheet?.chosen.isEmpty == true, "set back to what the plan proposes") && ok
        s.choose("Keep A", q, id)
        ok = check(s.state(id).sheet?.toDecide == 0, "the question is decided on its line") && ok
        s.apply(id); idle()
        ok = check(text(b, "notes.txt") == "from A" && text(a, "Films/Low Tide/tide.mov") == "only on B" && text(b, "Films/Salt Harbour (1999)/film.srt") == "subtitles, only on A"
                   && !fm.fileExists(atPath: b.appendingPathComponent("Films/Salt Harbor (1999)").path) && s.state(id).message?.hasPrefix("Done: 2 copied, 1 replaced") == true,
                   "synced: the decision is carried out, the new file goes into the folder that corresponds (\(s.state(id).message ?? ""))") && ok
        s.loadArchive(id); wait(m, seconds: 10) { s.state(id).archive != nil }
        ok = check(s.state(id).archive?.map(\.path) == ["notes.txt"] && s.state(id).archive?.first?.side == .b, "the file replaced is in B's archive") && ok

        try? fm.removeItem(at: a.appendingPathComponent("Films/Low Tide/tide.mov"))
        s.compare(id); idle()
        let gone = s.state(id).sheet?.groups(.questions, "").first?.lines ?? []
        ok = check(gone.count == 1 && gone.first.flatMap { s.state(id).sheet?.item($0).action } == .goneFromA, "a file removed on one side is a question") && ok
        s.choose("Remove on B", gone, id)
        ok = check(s.state(id).sheet?.removals == 1, "the removal is counted, to be confirmed") && ok
        s.apply(id); idle()
        s.loadArchive(id); wait(m, seconds: 10) { s.state(id).archive?.count == 2 }
        let kept = s.state(id).archive?.first { $0.path.hasSuffix("tide.mov") }
        ok = check(text(b, "Films/Low Tide/tide.mov") == nil && kept?.why == .removed, "decided: it goes to the archive") && ok
        if let kept { s.restore(kept, id, to: .whereItWas); idle() }
        ok = check(text(b, "Films/Low Tide/tide.mov") == "only on B", "and comes back from it") && ok

        // A plan left by a script: shown, waiting beside a comparison, done only as decided here.
        func leave(_ paths: [String]) -> SyncProposal? {
            let items = paths.map { ["action": "remove-on-b", "b": $0, "sizeB": text(b, $0)?.utf8.count ?? 0, "why": "an older version"] as [String: Any] }
            guard let t = s.task, let d = try? JSONSerialization.data(withJSONObject: ["version": 1, "a": a.path, "b": b.path, "items": items] as [String: Any]) else { return nil }
            return try? s.store.propose(SyncDocument(json: d), t, note: "Older versions")
        }
        put(b, "old 1.mov", "an old one"); put(b, "old 2.mov", "another old one"); put(b, "untouched.txt", "not in the plan")
        s.compare(id); idle()
        let left = leave(["old 1.mov", "old 2.mov"])
        s.reload()
        let waits = left != nil && s.state(id).proposal == left && s.state(id).sheet?.proposal == nil
        s.showProposal(id)
        ok = check(waits && s.state(id).sheet?.proposal == left && s.state(id).sheet?.removals == 2 && text(b, "old 1.mov") != nil, "a plan left by a script waits beside the comparison, then is shown; nothing is done") && ok
        let seen = s.state(id).sheet?.made
        let newer = leave(["old 2.mov", "old 1.mov"])
        s.reload()
        s.apply(id, made: seen); idle()
        ok = check(newer != nil && s.state(id).sheet?.proposal == newer && text(b, "old 1.mov") != nil && text(b, "old 2.mov") != nil, "a yes to a plan that was replaced meanwhile does nothing") && ok
        s.choose("Skip", [0], id)
        s.apply(id, made: s.state(id).sheet?.made); idle()
        ok = check(text(b, "old 1.mov") == nil && text(b, "old 2.mov") != nil && text(a, "untouched.txt") == nil && s.state(id).message?.hasPrefix("Done: 1 removed") == true
                   && s.state(id).proposal == nil && s.state(id).sheet == nil && s.store.proposalStamp(id) == nil, "it is done as decided, those lines only, once (\(s.state(id).message ?? ""))") && ok
        _ = leave(["old 2.mov"]); s.reload()
        let again = s.state(id).sheet?.proposal != nil
        s.discardProposal(id)
        ok = check(again && s.state(id).proposal == nil && s.state(id).sheet == nil && s.store.proposalStamp(id) == nil && text(b, "old 2.mov") != nil, "discarded: no file is touched") && ok

        s.change { $0.schedule = SyncSchedule(); $0.schedule.whenFilesChange = true; $0.schedule.settle = 5; $0.schedule.enabled = true }
        s.tick(); idle()
        put(a, "new.txt", "while nobody looks")
        wait(m, seconds: 30) { s.tick(); return text(b, "new.txt") != nil && s.state(id).work == nil }
        ok = check(text(b, "new.txt") == "while nobody looks", "files change: it runs by itself once they are still") && ok
        idle()
        s.change { $0.schedule.whenFilesChange = false; $0.schedule.times = [.init(every: .minutes, minutes: 60)] }
        put(a, "later.txt", "at its time")
        s.tick(); idle()
        let early = text(b, "later.txt") == nil
        s.tick(at: Date().addingTimeInterval(3700)); idle()
        ok = check(early && text(b, "later.txt") == "at its time", "a time that comes due runs it, not before") && ok
        let away = root.appendingPathComponent("B-away"), runs = s.state(id).runs.count
        try? fm.moveItem(at: b, to: away)
        s.tick(at: Date().addingTimeInterval(9000)); idle()
        ok = check(s.state(id).there.b == false && s.state(id).runs.count == runs && !fm.fileExists(atPath: b.path) && text(a, "later.txt") != nil, "a side that is not there: nothing runs, nothing is taken for removed") && ok
        try? fm.moveItem(at: away, to: b)
        s.reload()
        s.check(id); idle()
        ok = check(s.state(id).message?.hasPrefix("All the same") == true, "both sides read whole: \(s.state(id).message ?? "")") && ok
        s.remove(id)
        ok = check(s.tasks.isEmpty && text(a, "new.txt") != nil && text(b, "new.txt") != nil, "forgotten: the folders are not touched") && ok
        return ok
    }

    /// Batches prepared from the command line: shown and not started, started on request, stopped by a
    /// problem said, gone on with, removed. The store is in the test folder.
    static func batchFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let fm = FileManager.default
        let base = tmp.appendingPathComponent("BATCH")
        let raid = base.appendingPathComponent("RAID"), nas = base.appendingPathComponent("NAS")
        for d in [raid, nas] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        for card in ["C1", "C2"] {
            let d = base.appendingPathComponent(card + "/Clip")
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            for i in 1...3 { try? Data(repeating: UInt8(i), count: 200_000 + i).write(to: d.appendingPathComponent("\(card)_\(i).mxf")) }
        }
        let journal = try? Journal(url: base.appendingPathComponent("journal.sqlite"))
        func model() -> OffloadModel {
            let m = OffloadModel(settings: AppSettings(), persist: false, journal: journal)
            m.reportsFolder = base.appendingPathComponent("Reports")
            return m
        }
        let store = BatchStore(root: base.appendingPathComponent("lib"))
        func add(_ json: String) -> String? {
            do { let b = try Batch(manifest: Data(json.utf8)); return try store.add(b, plan: BatchPlan.make(b)).id }
            catch { _ = check(false, "batch: \(error)"); return nil }
        }
        let m = model()
        m.startBatches(store)
        guard let id = add("""
        {"name": "Selftest", "defaults": {"to": ["\(raid.path)", "\(nas.path)"], "hash": "md5"},
         "jobs": [{"id": "one", "from": "\(base.path)/C1"}, {"id": "two", "from": "\(base.path)/C2", "label": "SUB/C2", "include": ["Clip/C2_1.mxf"]}]}
        """) else { return false }
        wait(m, seconds: 5) { !m.batches.isEmpty }
        wait(m, seconds: 1.5) { false }
        ok = check(m.batches.first?.id == id && m.jobs.isEmpty && (try? store.status(id).state) == .prepared, "a batch from the command line is shown, and waits") && ok
        try? store.ask(.start, id)
        wait(m, seconds: 30) { (try? store.status(id).state) == .done }
        let s = try? store.status(id)
        ok = check(s?.state == .done && s?.sealed == true && s?.jobs.allSatisfy { $0.destinations.allSatisfy { $0.state == "sealed" && $0.mhl != nil } } == true,
                   "started on request: sealed on both destinations, and said (\(s?.state.rawValue ?? "none"))") && ok
        ok = check(fm.fileExists(atPath: nas.path + "/SUB/C2/Clip/C2_1.mxf") && !fm.fileExists(atPath: nas.path + "/SUB/C2/Clip/C2_2.mxf"), "only what the batch selects is copied") && ok
        ok = check(m.jobs.allSatisfy { $0.spec.options.algorithms == [.md5] && $0.certificate != nil } && m.history.count == 2, "with the batch's checksum, a certificate and a HISTORY entry") && ok
        ok = check(m.batches.isEmpty, "a finished batch leaves the list") && ok

        // The command line itself, as an agent runs it, against this app.
        let tool = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("replica")
        if fm.isExecutableFile(atPath: tool.path) {
            func replica(_ args: [String]) -> (code: Int32, json: [String: Any]) {
                let p = Process(), out = Pipe()
                p.executableURL = tool; p.standardOutput = out
                p.arguments = ["batch"] + args + ["--json", "--library", store.root.path]
                guard (try? p.run()) != nil else { return (-1, [:]) }
                wait(m, seconds: 40) { !p.isRunning }
                if p.isRunning { p.terminate() }
                let d = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return (p.terminationStatus, (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:])
            }
            let file = base.appendingPathComponent("cli.json")
            try? Data(#"{"name": "CLI", "jobs": [{"from": "\#(base.path)/C1", "label": "CLI", "to": "\#(raid.path)"}]}"#.utf8).write(to: file)
            let added = replica(["add", file.path])
            let cli = added.json["id"] as? String ?? "none"
            ok = check(added.code == 0 && added.json["state"] as? String == "prepared", "replica batch add prepares it") && ok
            let early = replica(["status", cli, "--wait", "--timeout", "1"])
            ok = check(early.code == 5, "replica batch status --wait gives up in time, with 5 (\(early.code))") && ok
            let run = replica(["start", cli, "--wait"])
            ok = check(run.code == 0 && run.json["sealed"] as? Bool == true, "replica batch start --wait: sealed, 0 (\(run.code))") && ok
            ok = check(replica(["start", cli]).code == 1, "a finished batch is not started again") && ok
            try? Data(#"{"jobs": [{"from": "\#(base.path)/NONE", "to": "\#(raid.path)"}]}"#.utf8).write(to: file)
            let wrong = replica(["add", file.path, "--start"])
            ok = check(wrong.code == 2 && (wrong.json["problems"] as? [Any])?.count == 1, "a batch that cannot work is refused with its problem, 2") && ok
        } else { print("- replica not built beside the app: its batch commands were not run") }

        // A file in the way: not sealed, said; out of the way, starting again finishes it.
        let blocked = raid.appendingPathComponent("C1b/Clip/C1_2.mxf")
        try? fm.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("another file".utf8).write(to: blocked)
        guard let bad = add("""
        {"jobs": [{"id": "x", "from": "\(base.path)/C1", "label": "C1b", "to": "\(raid.path)"}]}
        """) else { return false }
        wait(m, seconds: 5) { !m.batches.isEmpty }
        m.startBatch(bad)
        wait(m, seconds: 30) { (try? store.status(bad).state) == .failed }
        let f = try? store.status(bad)
        ok = check(f?.state == .failed && f?.jobs[0].destinations[0].failures.first?.kind == "conflict" && (try? Data(contentsOf: blocked)) == Data("another file".utf8),
                   "a different file in the way is kept, and the batch says why it is not sealed") && ok
        try? fm.removeItem(at: blocked)
        m.startBatch(bad)
        wait(m, seconds: 30) { (try? store.status(bad).state) == .done }
        ok = check((try? store.status(bad).sealed) == true, "started again once it is gone, the batch is sealed") && ok

        // A source gone since the batch was prepared; then the app quits and comes back.
        guard let gone = add("""
        {"name": "Gone", "jobs": [{"id": "x", "from": "\(base.path)/C2", "label": "C2c", "to": "\(raid.path)"}]}
        """) else { return false }
        wait(m, seconds: 5) { !m.batches.isEmpty }
        try? fm.moveItem(at: base.appendingPathComponent("C2"), to: base.appendingPathComponent("AWAY"))
        try? store.ask(.start, gone)
        wait(m, seconds: 10) { (try? store.status(gone).problems.isEmpty) == false }
        ok = check((try? store.status(gone).state) == .prepared && (try? store.status(gone).problems.first?.field) == "from", "a source gone since is said, nothing starts") && ok
        try? fm.moveItem(at: base.appendingPathComponent("AWAY"), to: base.appendingPathComponent("C2"))
        m.batchTimer?.invalidate(); m.batchPresence = nil; m.batchStore = nil
        if var w = try? store.saved(gone) { w.state = .running; w.jobs[0].state = .running; try? store.save(w) }
        let again = model()
        again.startBatches(store)
        ok = check(again.batches.map(\.id) == [gone] && again.batches.first?.status.state == .interrupted && again.jobs.isEmpty,
                   "after a restart an unfinished batch is there again and does not start by itself") && ok
        try? store.ask(.remove, gone)
        wait(again, seconds: 5) { again.batches.isEmpty }
        ok = check((try? store.status(gone).state) == .removed, "removed on request, and said") && ok
        again.batchTimer?.invalidate(); again.batchPresence = nil; again.batchStore = nil
        return ok
    }

    /// Cockpit's side of docs/bridge.md § 13, as its own tests describe it.
    private actor CopiesCockpit: CockpitCopyService {
        let copy: CockpitCopy
        var states: [String: String] = [:], claims: [String: String] = [:], messages: [String: String] = [:]
        var stop: Set<String> = [], down = false, seqs: [Int] = [], results = 0
        init(_ c: CockpitCopy) { copy = c }
        func set(stop: Set<String> = [], down: Bool = false) { self.stop = stop; self.down = down }
        func give(back id: String) { states[id] = nil; claims[id] = nil }
        private func reach() throws { if down { throw URLError(.cannotConnectToHost) } }
        func copies() throws -> [CockpitCopy] {
            try reach()
            var c = copy
            c.disks.removeAll { states[$0.id] != nil }
            return c.disks.isEmpty ? [] : [c]
        }
        func claim(_ id: String, _ c: CockpitClaim) throws {
            try reach()
            for d in c.disks where states[d.id] != nil && claims[d.id] != c.claim { throw CockpitBridge.Refusal(code: 409, message: #"{"error":"Already taken."}"#) }
            for d in c.disks { states[d.id] = "taken"; claims[d.id] = c.claim }
        }
        func progress(_ id: String, _ p: CockpitProgress) throws -> [String] { try reach(); seqs.append(p.seq); return p.disks.map(\.id).filter(stop.contains) }
        func result(_ id: String, _ r: CockpitResult) throws {
            try reach(); results += 1
            for d in r.disks {
                guard claims[d.id] == r.claim else { throw CockpitBridge.Refusal(code: 404, message: #"{"error":"Unknown."}"#) }
                states[d.id] = d.state.rawValue; messages[d.id] = d.message
            }
        }
    }

    /// Disks handed over by Cockpit: what is shared read once, one disk now and another later, Cockpit
    /// away when a disk ends, a disk stopped from Cockpit, a copy that fails and is taken out.
    static func cockpitCopyFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let fm = FileManager.default
        let base = tmp.appendingPathComponent("COCKPIT-COPIES"), nas = base.appendingPathComponent("NAS")
        for (p, n) in [("H264/common.mov", 400_000), ("H264/fund.mov", 90_000), ("DCP/OV/v.mxf", 600_000)] {
            let u = nas.appendingPathComponent("FILM/MASTERS/" + p)
            try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(repeating: 7, count: n).write(to: u)
        }
        let volumes = ["P", "F", "T"].map { n -> MountedVolume in
            let u = base.appendingPathComponent(n)
            try? fm.createDirectory(at: u, withIntermediateDirectories: true)
            return MountedVolume(url: u, name: n, total: 1 << 40, available: 1 << 40, isRemovable: true, isEjectable: true, isInternal: false, isNetwork: false, format: "")
        }
        func item(_ k: CockpitCopy.Item.Kind, _ folder: String, _ name: String, _ bytes: UInt64, _ on: [String]) -> CockpitCopy.Item {
            .init(kind: k, path: "FILM/MASTERS/\(folder)/\(name)", folder: folder, name: name, bytes: bytes, disks: on)
        }
        let copy = CockpitCopy(id: "c1", name: "Film", source: .init(server: "nas", share: "WORK", root: ""),
                               disks: [.init(id: "p", name: "Producer"), .init(id: "f", name: "Fund"), .init(id: "t", name: "Channel")],
                               items: [item(.file, "H264", "common.mov", 400_000, ["p", "f", "t"]), item(.folder, "DCP", "OV", 600_000, ["p", "f"]),
                                       item(.file, "H264", "fund.mov", 90_000, ["f"])])
        let cockpit = CopiesCockpit(copy)
        func ask<T: Sendable>(_ m: OffloadModel, _ what: @escaping @Sendable () async -> T) -> T? {
            var out: T?
            Task { @MainActor in out = await what() }
            wait(m, seconds: 5) { out != nil }
            return out
        }
        let journal = try? Journal(url: base.appendingPathComponent("journal.sqlite"))
        let settings = base.appendingPathComponent("settings"), store = BatchStore(root: base.appendingPathComponent("lib"))
        func model() -> OffloadModel {
            let m = OffloadModel(settings: AppSettings(), persist: false, settingsFolder: settings, journal: journal)
            m.reportsFolder = base.appendingPathComponent("Reports")
            m.cockpitCopies.service = cockpit; m.cockpitCopies.volumes = volumes; m.cockpitCopies.findSource = { _ in nas }
            m.startBatches(store)
            return m
        }
        let m = model(), c = m.cockpitCopies
        func until(_ s: TimeInterval, _ done: @escaping () -> Bool) { let end = Date().addingTimeInterval(s); while !done() && Date() < end { c.tick(); wait(m, seconds: 0.2, until: done) } }
        c.refresh(); wait(m, seconds: 5) { !c.waiting.isEmpty }
        ok = check(c.waiting.first?.disks.count == 3 && m.jobs.isEmpty, "Cockpit's disks are listed, nothing is copied") && ok
        ok = check(c.linked, "the COPY screen can say it is linked to Cockpit") && ok

        // Two of the three, Cockpit away at the end.
        c.pick(volumes[0].url.path, for: "p", of: "c1"); c.pick(volumes[1].url.path, for: "f", of: "c1")
        c.begin(c.waiting[0]); wait(m, seconds: 10) { !m.batches.isEmpty }
        _ = ask(m) { await cockpit.set(down: true); return true }
        wait(m, seconds: 30) { m.batches.isEmpty && !m.jobs.isEmpty }
        until(1.5) { false }
        ok = check(m.jobs.count == 2 && m.jobs.allSatisfy { $0.state == .sealed } && m.jobs.last?.spec.destinations.count == 2,
                   "what two disks share is read once, then the rest: sealed (\(m.jobs.map(\.state.rawValue)))") && ok
        ok = check(fm.fileExists(atPath: volumes[1].url.path + "/H264/fund.mov") && !fm.fileExists(atPath: volumes[0].url.path + "/H264/fund.mov")
                   && fm.fileExists(atPath: volumes[0].url.path + "/DCP/OV/v.mxf"), "each disk has its own files, at its top") && ok
        ok = check(c.record.first?.untold.count == 2 && c.waiting.first?.disks.map(\.id) == ["t"], "Cockpit away: the end of each disk is kept") && ok
        m.batchTimer?.invalidate(); m.batchPresence = nil; m.batchStore = nil

        // The app quits, comes back, and Cockpit is there again.
        let n = model(), d = n.cockpitCopies
        func untilN(_ s: TimeInterval, _ done: @escaping () -> Bool) { let end = Date().addingTimeInterval(s); while !done() && Date() < end { d.tick(); wait(n, seconds: 0.2, until: done) } }
        _ = ask(n) { await cockpit.set(); return true }
        untilN(15) { d.record.isEmpty }
        let told = ask(n) { await cockpit.states } ?? [:]
        ok = check(told["p"] == "sealed" && told["f"] == "sealed" && told["t"] == nil && d.record.isEmpty, "said after a restart, once Cockpit answers (\(told))") && ok

        // The third later, stopped from Cockpit before it is over; then handed over again.
        d.refresh(); wait(n, seconds: 5) { !d.waiting.isEmpty }
        let wrong = nas.appendingPathComponent("FILM/MASTERS/H264/common.mov"), whole = try? Data(contentsOf: wrong)
        try? Data("changed".utf8).write(to: wrong)
        d.pick(volumes[2].url.path, for: "t", of: "c1"); d.begin(d.waiting[0]); wait(n, seconds: 10) { d.refusals["c1"] != nil }
        let before = ask(n) { await cockpit.states["t"] ?? "free" }
        ok = check(d.refusals["c1"]?.first?.contains("prepare it again") == true && before == "free" && n.batches.isEmpty, "a master changed since: said, the disk is not taken") && ok
        try? whole?.write(to: wrong)

        let blocked = volumes[2].url.appendingPathComponent("H264/common.mov")
        try? fm.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("another".utf8).write(to: blocked)
        d.begin(d.waiting[0]); wait(n, seconds: 10) { d.warnings["c1"] != nil }
        ok = check(d.warnings["c1"]?.first?.contains("never replaces") == true && n.batches.isEmpty, "another file in the way: read first, started only if asked again") && ok
        d.begin(d.waiting[0], anyway: true)
        untilN(20) { d.record.first?.disks.first?.told == .failed }
        let failed = ask(n) { await (cockpit.states["t"] ?? "", cockpit.messages["t"] ?? "") }
        ok = check(failed?.0 == "failed" && failed?.1.contains("common.mov") == true && (try? Data(contentsOf: blocked)) == Data("another".utf8),
                   "started all the same: not sealed, Cockpit is told which file (\(failed?.1 ?? ""))") && ok
        try? fm.removeItem(at: blocked)
        if let id = n.batches.first?.id { n.startBatch(id) }
        untilN(20) { d.record.isEmpty }
        ok = check(ask(n) { await cockpit.states["t"] ?? "" } == "sealed", "gone on with once it is out of the way: sealed after all") && ok

        // Two disks again, one of them stopped from Cockpit: the other one waits for the operator.
        _ = ask(n) { await cockpit.give(back: "p"); await cockpit.give(back: "t"); return true }
        for v in volumes { try? fm.removeItem(at: v.url); try? fm.createDirectory(at: v.url, withIntermediateDirectories: true) }
        d.refresh(); wait(n, seconds: 5) { d.waiting.first?.disks.count == 2 }
        n.settings.copiesAtOnce = 1
        d.pick(volumes[0].url.path, for: "p", of: "c1"); d.pick(volumes[2].url.path, for: "t", of: "c1")
        d.begin(d.waiting[0]); wait(n, seconds: 10) { n.batches.first?.status.state.isActive == true }
        if let id = n.batches.first?.id { n.stopBatch(id) }
        wait(n, seconds: 10) { n.batches.first?.status.state.isActive == false }
        if n.batches.first?.status.state.canStart == true {
            _ = ask(n) { await cockpit.set(stop: ["t"]); return true }
            untilN(15) { d.record.first?.disks.last?.told == .stopped }
            _ = ask(n) { await cockpit.set(); return true }
            ok = check(n.batches.count == 1 && n.batches.first?.status.state == .prepared && n.batches.first?.batch.jobs.allSatisfy { $0.to == [volumes[0].url.path] } == true,
                       "stopped from Cockpit: that disk only, the other waits for Start") && ok
            wait(n, seconds: 10) { !n.jobs.contains(where: \.isActive) }
            if let id = n.batches.first?.id { n.startBatch(id) }
        } else { print("- the copy was over before it could be stopped: stopping from Cockpit was not tried") }
        untilN(20) { d.record.isEmpty }
        ok = check(ask(n) { await cockpit.states["p"] ?? "" } == "sealed", "and is sealed") && ok
        let seqs = ask(n) { await cockpit.seqs } ?? []
        ok = check(!fm.fileExists(atPath: settings.appendingPathComponent("cockpit-copies.json").path + ".tmp") && seqs.allSatisfy { $0 > 0 }, "progress is numbered") && ok
        n.batchTimer?.invalidate(); n.batchPresence = nil; n.batchStore = nil
        return ok
    }

    /// Settings migration, COPY mode, drive rule (incremental shuttle) and folder rule.
    static func automation(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        // 1. A settings.json written by the previous version keeps everything.
        let old = #"{"destinations":[{"id":"8D2C1B53-2C6E-4A51-9C3B-1F0E5C6A7B10","kind":"shuttle","name":"NAVETTE_01","path":"/Volumes/NAVETTE_01","receivesEveryCard":true}],"nextReportNumber":3,"preset":{"algorithms":["xxh128"],"dayRolloverHour":4,"ejectWhenSealed":false,"folderTemplate":{"pattern":"{project}/{card}"},"name":"Default","rereadSource":false,"verification":"readback","writeCertificate":true},"project":{"cameraLetter":"A","name":"PROJET","nextCounter":1,"operatorName":"","shootDay":"DAY01"}}"#
        func legacyFolder(_ json: String, _ name: String) -> URL {
            let f = tmp.appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            try? Data(json.utf8).write(to: AppSettings.legacyURL(in: f))
            return f
        }
        let oldFolder = legacyFolder(old, "settings-old")
        let migrated = AppSettings.load(from: oldFolder)
        // 1b. An smb://user:password@ share from an earlier version: the password leaves settings.json
        //     (to a stand-in keychain here), everything else stays; a refused keychain drops it with a message.
        let withShare = #"{"destinations":[{"id":"8D2C1B53-2C6E-4A51-9C3B-1F0E5C6A7B11","kind":"nas","name":"PROJECTS","path":"/Volumes/PROJECTS","remoteURL":"smb://dit:s3cret@192.0.2.10/PROJECTS"},{"id":"8D2C1B53-2C6E-4A51-9C3B-1F0E5C6A7B12","kind":"raid","name":"RAID","path":"/Volumes/RAID"}],"nextReportNumber":7,"project":{"cameraLetter":"B","name":"PROJET","nextCounter":4,"operatorName":"A. Dupont","shootDay":"DAY02"},"notifications":{"webhookURL":"https://hooks.example.org/legacy"}}"#
        let shareFolder = legacyFolder(withShare, "settings-share")
        var shared = AppSettings.load(from: shareFolder)
        var kept: [String: String] = [:]
        let notes = shared.moveSMBPasswordsToKeychain { kept[$0] = $1; return true }
        ok = check(shared.destinations[0].remoteURL == "smb://192.0.2.10/PROJECTS" && shared.destinations[0].remoteUser == "dit"
                   && kept == ["smb:smb://192.0.2.10/projects": "s3cret"] && notes.count == 1 && !notes[0].contains("s3cret")
                   && shared.destinations[1].path == "/Volumes/RAID" && shared.nextReportNumber == 7 && shared.project.name == "PROJET"
                   && shared.project.operatorName == "A. Dupont", "an SMB password saved in settings.json moves to the keychain, nothing else changes") && ok
        var refused = AppSettings.load(from: legacyFolder(withShare, "settings-share-refused"))
        let dropped = refused.moveSMBPasswordsToKeychain { _, _ in false }
        let encoded = String(decoding: (try? JSONEncoder().encode(refused.destinations)) ?? Data(), as: UTF8.self)
        ok = check(!encoded.contains("s3cret") && dropped.first?.contains("Connect to the share again") == true,
                   "a password the keychain refuses is dropped from settings.json, with a message") && ok
        // 1c. The legacy webhook: an edit moves it to the keychain, clearing it switches it off everywhere.
        var n = shared.notifications
        var fakeKeychain: String?
        n.storeWebhook("https://hooks.example.org/new", store: { fakeKeychain = $0.isEmpty ? nil : $0; return true }, read: { fakeKeychain })
        ok = check(n.webhookURL.isEmpty && fakeKeychain == "https://hooks.example.org/new", "an edited webhook leaves settings.json for the keychain") && ok
        n.webhookURL = "https://hooks.example.org/legacy"; fakeKeychain = nil
        n.storeWebhook("", store: { fakeKeychain = $0.isEmpty ? nil : $0; return true }, read: { fakeKeychain })
        ok = check(n.webhookURL.isEmpty && fakeKeychain == nil, "clearing the webhook removes it everywhere") && ok

        ok = check(migrated.destinations.first?.name == "NAVETTE_01" && migrated.destinations.first?.kind == .shuttle
                   && migrated.project.name == "PROJET" && migrated.preset.folderTemplate.pattern == "{project}/{card}"
                   && migrated.nextReportNumber == 3 && migrated.copyPreset.dataTemplate.pattern == "{card}" && migrated.rules.isEmpty,
                   "previous settings.json migrates without losing anything") && ok
        // 1d. Projects: the old file becomes preferences + destinations + one project offloading to all of them,
        //     kept beside them as settings.before-projects.json (without the SMB password).
        let fm = FileManager.default
        ok = check(fm.fileExists(atPath: AppSettings.preferencesURL(in: oldFolder).path)
                   && fm.fileExists(atPath: AppSettings.destinationsURL(in: oldFolder).path)
                   && AppSettings.projectURL(migrated.currentProject.id, in: oldFolder)?.lastPathComponent == "PROJET.arproj"
                   && !fm.fileExists(atPath: AppSettings.legacyURL(in: oldFolder).path)
                   && fm.fileExists(atPath: AppSettings.legacyKeptURL(in: oldFolder).path)
                   && migrated.currentProject.destinationIDs == migrated.destinations.map(\.id)
                   && migrated.copyPreset.algorithms == [.xxh128] && migrated.preset.algorithms == [.xxh128],
                   "settings.json becomes preferences, destinations and a project, and is kept aside") && ok
        ok = check(AppSettings.load(from: oldFolder) == migrated, "the new files read back as they were written") && ok
        let keptShare = (try? String(contentsOf: AppSettings.legacyKeptURL(in: shareFolder), encoding: .utf8)) ?? "missing"
        let newShare = (try? String(contentsOf: AppSettings.destinationsURL(in: shareFolder), encoding: .utf8)) ?? "missing"
        ok = check(!keptShare.contains("s3cret") && keptShare.contains("A. Dupont") && !newShare.contains("s3cret")
                   && shared.preferences.operatorName == "A. Dupont",
                   "no SMB password in the kept settings.json or the new files; the DIT signs COPY") && ok
        ok = check(projects(tmp: tmp, check: check), "projects") && ok

        // 2. COPY mode + a drive rule on a "shuttle".
        let shuttle = tmp.appendingPathComponent("NAVETTE_TEST")
        let nas = tmp.appendingPathComponent("NAS2")
        try? FileManager.default.createDirectory(at: shuttle.appendingPathComponent("PROJET/SCENARIO"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: nas, withIntermediateDirectories: true)
        try? Data(repeating: 7, count: 2_000_000).write(to: shuttle.appendingPathComponent("PROJET/rush1.mov"))
        try? Data("script".utf8).write(to: shuttle.appendingPathComponent("PROJET/SCENARIO/v12.txt"))
        var s = AppSettings()
        s.project.name = "Selftest"
        let m = OffloadModel(settings: s, persist: false, journal: try? Journal(url: tmp.appendingPathComponent("journal2.sqlite")))
        m.reportsFolder = tmp.appendingPathComponent("Reports2")
        guard let d = m.addDestination(nas, kind: .nas) else { return check(false, "destination added") }
        // COPY: a source added by hand goes to every destination, so Start works straight away.
        let reports = tmp.appendingPathComponent("RAPPORTS")
        try? FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        try? Data("x".utf8).write(to: reports.appendingPathComponent("a.txt"))
        m.addSourceFolder(reports, mode: .copy)
        ok = check(m.sources.first { $0.url == reports }?.targets == [d.id] && m.pendingSources(.copy).count == 1,
                   "a COPY source is linked to the destinations and can start") && ok
        if let r = m.sources.first(where: { $0.url == reports }) { m.removeSource(r) }
        m.saveRule(WatchRule(name: "Navettes", trigger: .volumeName("NAVETTE*"), destinationIDs: [d.id]))
        let vol = MountedVolume(url: shuttle, name: "NAVETTE_TEST", total: 4_000_000_000_000, available: 1, isRemovable: false,
                                isEjectable: false, isInternal: false, isNetwork: false, format: "APFS")
        let info = CardDetector.detect(root: shuttle, volumeName: vol.name)
        ok = check(info.media == .data, "a working drive is detected as a drive, not a card") && ok
        m.volumeDetected(vol, info: info, justMounted: true)
        wait(m, seconds: 30) { !m.jobs.contains(where: \.isActive) }
        let job = m.jobs.first
        ok = check(job?.mode == .copy && job?.state == .sealed, "drive rule started a COPY job on mount and sealed it") && ok
        let copied = nas.appendingPathComponent("NAVETTE_TEST/PROJET/rush1.mov")
        ok = check(FileManager.default.fileExists(atPath: copied.path), "COPY lands as it is: NAS2/NAVETTE_TEST/PROJET/…") && ok
        ok = check(job?.spec.options.incremental == true, "drive rule copies incrementally") && ok

        // The shuttle comes back with one more file: only that one is copied.
        try? Data(repeating: 9, count: 500_000).write(to: shuttle.appendingPathComponent("PROJET/rush2.mov"))
        m.removeSource(m.sources.first!)
        m.volumeDetected(vol, info: info, justMounted: true)
        wait(m, seconds: 30) { !m.jobs.contains(where: \.isActive) }
        let second = m.jobs.first?.result
        ok = check(m.jobs.first?.state == .sealed && second?.destinations.first?.unchanged == 2, "second plug-in only adds the new file") && ok

        // 3. A folder rule: copies once the folder stops changing.
        let drop = tmp.appendingPathComponent("EXPORTS")
        try? FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        try? Data(repeating: 1, count: 300_000).write(to: drop.appendingPathComponent("master.mov"))
        let before = m.jobs.count
        m.saveRule(WatchRule(name: "Exports", trigger: .folder(path: drop.path, settleSeconds: 5), destinationIDs: [d.id]))
        wait(m, seconds: 40) { m.jobs.count > before && !m.jobs.contains(where: \.isActive) }
        ok = check(m.jobs.count > before && m.jobs.first?.state == .sealed
                   && FileManager.default.fileExists(atPath: nas.appendingPathComponent("EXPORTS/master.mov").path),
                   "folder rule copied the folder once it settled") && ok
        return ok
    }

    /// TAPE through the real TapeModel on a simulated library: plan, format a blank tape, write, verify, catalogue, label, restore.
    /// A Cockpit that answers from memory (docs/bridge.md § 1b and § 1c), for the self-test.
    final class StandInCockpit: CockpitLive.Source, @unchecked Sendable {
        var volumes: [CockpitCatalogue.Volume] = []
        var lines: [String: [CockpitCatalogue.Line]] = [:]
        func tree(_ v: String) -> TapeTree {
            TapeTree(tape: v, rows: (lines[v] ?? []).map { .init(tape: v, path: $0.path, size: $0.size ?? 0, modified: nil, xxh64: nil, xxh128: nil) })
        }
        func volumes() async throws -> [CockpitCatalogue.Volume] { volumes }
        func page(volume: String, page: String?) async throws -> CockpitCatalogue.Page { try await self.page(volume: volume, under: "", page: page) }
        func page(volume: String, under: String, page: String?) async throws -> CockpitCatalogue.Page {
            guard let v = volumes.first(where: { $0.name == volume }) else { throw CockpitBridge.Refusal(code: 404, message: "") }
            return .init(volume: volume, fingerprint: v.fingerprint,
                         files: (lines[volume] ?? []).filter { under.isEmpty || $0.path == under || $0.path.hasPrefix(under + "/") }, next: nil)
        }
        func search(_ text: String, volume: String?, limit: Int) async throws -> CockpitLive.Hits {
            var hits: [CockpitLive.Hit] = []
            for v in lines.keys.sorted() where volume == nil || v == volume {
                let t = tree(v)
                func walk(_ p: String) {
                    for f in t.folders(in: p) {
                        if f.name.localizedCaseInsensitiveContains(text) { hits.append(.init(volume: v, path: f.path, folder: true)) } else { walk(f.path) }
                    }
                    for f in t.files(in: p) where (f.path as NSString).lastPathComponent.localizedCaseInsensitiveContains(text) {
                        hits.append(.init(volume: v, path: f.path, folder: false, size: f.size))
                    }
                }
                walk("")
            }
            return .init(hits: Array(hits.prefix(limit)), more: hits.count > limit)
        }
        func folder(volume: String, path: String) async throws -> CockpitLive.Listing {
            guard lines[volume] != nil else { throw CockpitBridge.Refusal(code: 404, message: "") }
            let t = tree(volume)
            return .init(volume: volume, path: path,
                         entries: t.folders(in: path).map { .init(name: $0.name, folder: true, files: $0.files, bytes: $0.bytes) }
                            + t.files(in: path).map { .init(name: ($0.path as NSString).lastPathComponent, folder: false, files: 1, bytes: $0.size) })
        }
    }

    /// Cockpit consulted live (docs/bridge.md § 1c): its tapes listed, browsed and searched in
    /// Cockpit, the copy imported before removed from the catalogue, and a restore from a tape only
    /// Cockpit knows, checked against what Cockpit gave, written nowhere in the catalogue.
    static func cockpitLiveFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let lib = tmp.appendingPathComponent("live-library")
        var s = AppSettings()
        s.tape.driver = "simulated"
        s.tape.simulatedLibrary = lib.path
        s.tape.exportFolder = tmp.appendingPathComponent("LiveExport").path
        let m = OffloadModel(settings: s, persist: false, journal: nil)
        m.reportsFolder = tmp.appendingPathComponent("Reports-live")
        // The catalogue before: the copy of Cockpit's imported in 0.5 (origin cockpit), a tape AlphaReplica wrote.
        if let c = try? TapeCatalog(url: FolderTapeDriver.catalogueURL(library: lib)) {
            try? c.upsertTape("ARCLTO8_901", generation: 8, capacity: 0, origin: "cockpit")
            try? c.addFiles([.init(tape: "ARCLTO8_901", path: "OLD/a.mov", size: 10, modified: nil, xxh64: nil, xxh128: nil)])
            try? c.upsertTape("ARCLTO8_050", generation: 8, capacity: 0, origin: "replica")
            try? c.addFiles([.init(tape: "ARCLTO8_050", path: "MINE/b.mov", size: 20, modified: nil, xxh64: nil, xxh128: nil)])
        }
        let cockpit = StandInCockpit()
        var lines: [CockpitCatalogue.Line] = []
        for (rel, n) in [("FILM_Z/RUSHES/A001.mov", 300_000), ("FILM_Z/RUSHES/A002.mov", 1_234), ("FILM_Z/notes.txt", 12)] {
            let u = lib.appendingPathComponent("ARCLTO8_900").appendingPathComponent(rel)
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data([UInt8]((0..<n).map { UInt8(($0 * 7 + rel.count) % 251) })).write(to: u)
            lines.append(.init(path: rel, size: UInt64(n), mtime: nil, xxh64: (try? FileHasher.hash(url: u, algorithms: [.xxh64]))?[.xxh64], xxh128: nil))
        }
        cockpit.lines = ["ARCLTO8_900(ltfs)": lines, "ARCLTO8_901": [.init(path: "OLD/a.mov", size: 10, mtime: nil, xxh64: nil, xxh128: nil)],
                         "ARCLTO8_050": [.init(path: "MINE/b.mov", size: 20, mtime: nil, xxh64: nil, xxh128: nil)]]
        cockpit.volumes = cockpit.lines.keys.sorted().map { v in
            .init(name: v, kind: "lto", generation: 8, files: cockpit.lines[v]!.count, bytes: cockpit.lines[v]!.reduce(0) { $0 + ($1.size ?? 0) },
                  fingerprint: "f1", catalogued: nil)
        }
        let t = TapeModel(app: m, catalogURL: tmp.appendingPathComponent("live-tapes.sqlite"))
        t.liveSourceOverride = cockpit
        wait(m, seconds: 20) { t.catalog != nil && t.catalogueStatus == nil }
        t.refreshCockpitLive(force: true)
        wait(m, seconds: 20) { t.cockpitLive && t.removingCockpitCopy == nil && !t.tapes.contains { $0.origin == "cockpit" } }
        ok = check(t.cockpitTapes.map(\.name) == ["ARCLTO8_900(ltfs)", "ARCLTO8_901"] && t.tapes.map(\.name) == ["ARCLTO8_050"]
                   && t.findTapes.map(\.name) == ["ARCLTO8_050"],
                   "Cockpit's tapes are listed live, a tape this Mac wrote stays its own, the copy imported before leaves the catalogue") && ok
        t.openTape("ARCLTO8_900(ltfs)")
        wait(m, seconds: 10) { t.liveListing("ARCLTO8_900(ltfs)", "") != nil }
        ok = check(t.liveListing("ARCLTO8_900(ltfs)", "")?.folders.map { "\($0.name) \($0.files)" } == ["FILM_Z 3"],
                   "a Cockpit tape is browsed folder by folder, in Cockpit") && ok
        t.closeTape()
        t.query = "rushes"
        t.searchSoon(delay: 0)
        let rushes = RestoreSelection.Item(tape: "ARCLTO8_900(ltfs)", path: "FILM_Z/RUSHES", isFolder: true)
        wait(m, seconds: 10) { !t.searching && t.itemTotals[rushes] != nil }
        ok = check(t.searchHits.folders == [.init(tape: "ARCLTO8_900(ltfs)", path: "FILM_Z/RUSHES")] && t.itemTotals[rushes]?.files == 2,
                   "a search finds Cockpit's folders in Cockpit, with their size") && ok
        t.toggle(rushes)
        let back = tmp.appendingPathComponent("RESTORED-LIVE")
        t.restoreSelected(to: back)
        wait(m, seconds: 10) { t.jobs.contains { $0.expectedFiles?.count == 2 } }
        t.simulatedLoad = "ARCLTO8_900"
        wait(m, seconds: 30) { t.log.contains { $0.text.hasPrefix("Restored") || $0.text.contains("NOT verified") } && t.busy == nil }
        ok = check(FileManager.default.fileExists(atPath: back.appendingPathComponent("FILM_Z/RUSHES/A001.mov").path)
                   && !FileManager.default.fileExists(atPath: back.appendingPathComponent("FILM_Z/notes.txt").path)
                   && t.log.contains { $0.text.hasPrefix("Restored 2 files") && $0.text.contains("verified against Cockpit's catalogue") }
                   && (try? t.catalog?.tape("ARCLTO8_900")) == .some(nil) && (try? t.catalog?.tape("ARCLTO8_900(ltfs)")) == .some(nil),
                   "a restore from a tape only Cockpit knows (named with \"(ltfs)\" in Cockpit) reads the tape without it, is checked against what Cockpit gave; nothing is written in the catalogue") && ok
        if !ok { for l in t.log { print("   log: \(l.text)") } }
        return ok
    }

    static func tapeFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        var s = AppSettings()
        s.tape.driver = "simulated"
        s.tape.simulatedLibrary = tmp.appendingPathComponent("library").path
        s.tape.newTapePrefix = "ARCLTO8_"
        s.tape.padDigits = 3
        s.tape.exportFolder = tmp.appendingPathComponent("CockpitExport").path
        let m = OffloadModel(settings: s, persist: false, journal: nil)
        m.reportsFolder = tmp.appendingPathComponent("Reports3")
        // The library's catalogue as an AlphaReplica 0.2.8 beside this one leaves it: rows added with
        // their paths decomposed (one file also catalogued composed). The app opens it in the
        // background and merges them there.
        let libCatalogue = FolderTapeDriver.catalogueURL(library: tmp.appendingPathComponent("library"))
        if let c = try? TapeCatalog(url: libCatalogue) {
            try? c.upsertTape("VAULT_OLD_01", generation: 7, capacity: 0, origin: "canister")
            try? c.addFiles([TapeCatalog.FileRow(tape: "VAULT_OLD_01", path: "Sc\u{00E8}ne/a.mov", size: 10, modified: nil, xxh64: nil, xxh128: nil)])
        }
        var raw: OpaquePointer?
        if sqlite3_open(libCatalogue.path, &raw) == SQLITE_OK {
            sqlite3_exec(raw, "INSERT INTO files VALUES('VAULT_OLD_01', 'Sce' || char(768) || 'ne/a.mov', 10, 1, '00000000000000aa', NULL);"
                            + "INSERT INTO files VALUES('VAULT_OLD_01', 'Sce' || char(768) || 'ne/b.mov', 20, 1, NULL, NULL);", nil, nil, nil)
        }
        sqlite3_close(raw)
        let t = TapeModel(app: m, catalogURL: tmp.appendingPathComponent("tapes.sqlite"))
        ok = check(t.catalog == nil && t.catalogueStatus != nil, "the catalogue opens in the background, with a status in the TAPE pane") && ok
        wait(m, seconds: 20) { t.catalog != nil && t.catalogueStatus == nil }
        let old = t.tapes.first { $0.name == "VAULT_OLD_01" }
        ok = check(old?.fileCount == 2 && old?.used == 30 && t.log.contains { $0.text.contains("one Unicode form (2 rows)") }
                   && FileManager.default.fileExists(atPath: libCatalogue.path + ".before-nfc"),
                   "rows an older AlphaReplica added decomposed are merged in the background, after a copy of the catalogue") && ok
        let film = tmp.appendingPathComponent("RAID/ProjetExemple")
        try? FileManager.default.createDirectory(at: film.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
        for i in 0..<3 { try? Data(repeating: UInt8(i + 1), count: 400_000).write(to: film.appendingPathComponent("MASTER/reel\(i).mov")) }
        t.addUnit(film)
        wait(m, seconds: 10) { t.units.first?.bytes ?? 0 > 0 }
        t.simulatedLoad = nil
        t.refreshDrive()
        wait(m, seconds: 10) { t.driveStatus.hasPrefix("Blank") }
        ok = check(t.plan.assignments.first?.tape == "ARCLTO8_001" && t.writableNow != nil, "plan puts the film on new tape ARCLTO8_001 (blank in drive)") && ok
        t.write()
        wait(m, seconds: 60) { t.busy == nil && t.log.contains { $0.text.contains("sealed") || $0.level == .error } }
        ok = check(t.tapes.first?.name == "ARCLTO8_001" && t.tapes.first?.fileCount == 3, "tape written, verified and catalogued (3 files)") && ok
        ok = check(t.lastLabel.map { FileManager.default.fileExists(atPath: $0.path) } == true, "tape label PDF written") && ok
        // A simulated library has its own catalogue and export: never the folder Cockpit reads.
        let simExport = FolderTapeDriver.exportURL(library: tmp.appendingPathComponent("library"))
        wait(m, seconds: 5) { FileManager.default.fileExists(atPath: simExport.appendingPathComponent("tapes/ARCLTO8_001.jsonl").path) }
        ok = check(FileManager.default.fileExists(atPath: simExport.appendingPathComponent("tapes/ARCLTO8_001.jsonl").path)
                   && !FileManager.default.fileExists(atPath: tmp.appendingPathComponent("CockpitExport").path)
                   && !FileManager.default.fileExists(atPath: tmp.appendingPathComponent("tapes.sqlite").path),
                   "simulated tapes exported to the library's own folder, not the real export or catalogue") && ok
        // The search index beside the catalogue follows it in the background: the tape just written is
        // read into it, and a search then goes through it.
        wait(m, seconds: 20) { t.indexing == nil && ((try? TapeSearchIndex(url: TapeSearchIndex.url(beside: t.catalogURL)).indexed()["ARCLTO8_001"]) == t.revisions["ARCLTO8_001"]) }
        let indexed = (try? TapeSearchIndex(url: TapeSearchIndex.url(beside: t.catalogURL)).indexed()) ?? [:]
        let viaIndex = CatalogueSearch.run("reel1", tapes: t.tapes.map(\.name), revisions: t.revisions, catalog: t.catalog!,
                                           index: try? TapeSearchIndex(url: TapeSearchIndex.url(beside: t.catalogURL)), limit: 100)
        ok = check(indexed["ARCLTO8_001"]?.files == 3 && indexed["ARCLTO8_001"] == t.revisions["ARCLTO8_001"] && viaIndex.slow.isEmpty
                   && viaIndex.rows.map(\.path) == ["ProjetExemple/MASTER/reel1.mov"],
                   "the search index follows the catalogue in the background, and a search goes through it") && ok
        t.query = "reel1"
        t.search()
        t.restoreSelection.set(t.results.map { .init(tape: $0.tape, path: $0.path, isFolder: false) })
        let back = tmp.appendingPathComponent("RESTORED")
        t.restoreSelected(to: back)
        wait(m, seconds: 30) { t.busy == nil && t.jobs.allSatisfy { !$0.phase.isActive } }
        ok = check(FileManager.default.fileExists(atPath: back.appendingPathComponent("ProjetExemple/MASTER/reel1.mov").path)
                   && t.log.contains { $0.text.hasPrefix("Restored") && $0.text.contains("verified against the catalogue") },
                   "restore from tape verified against the catalogue") && ok
        ok = check(t.driveStates["0"]?.holds == .ejected("ARCLTO8_001") && (t.driver as? FolderTapeDriver)?.slot("0") == .ejected("ARCLTO8_001")
                   && (t.driver as? FolderTapeDriver)?.loads["0"] == nil,
                   "the tape is ejected after a verified restore (never after a write), left in the drive's mouth, not loaded back by the look") && ok

        // The export says when each tape was formatted: the blank tape the session formatted, a tape
        // formatted from the pane, and one erased under another name (whose entries and .jsonl go).
        let export = simExport
        func exported() -> [String: [String: Any]] {
            guard let d = try? Data(contentsOf: export.appendingPathComponent("tapes.json")),
                  let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [:] }
            return Dictionary(a.compactMap { o in (o["name"] as? String).map { ($0, o) } }, uniquingKeysWith: { a, _ in a })
        }
        ok = check(exported()["ARCLTO8_001"]?["formatted"] is String, "tapes.json: the blank tape the session formatted has its format date") && ok
        func format(_ f: TapeFormat, confirmed: String? = nil) -> Bool {
            var done = false, failed = false
            t.format(f, confirmed: confirmed) { e in done = true; failed = e != nil }
            wait(m, seconds: 30) { done }
            wait(m, seconds: 10) { t.busy == nil && !t.driveStatus.hasPrefix("Checking") }
            return done && !failed
        }
        t.simulatedLoad = nil
        t.refreshDrive()
        wait(m, seconds: 10) { t.driveStatus.hasPrefix("Blank") }
        let formatted = format(TapeFormat(name: "ARCLTO8_002", serial: "261207"))
        wait(m, seconds: 10) { exported()["ARCLTO8_002"] != nil }
        ok = check(formatted && exported()["ARCLTO8_002"]?["formatted"] is String && t.loadedTape == "ARCLTO8_002",
                   "a tape formatted from the pane is exported with its format date") && ok
        // The pane's name is not trusted: confirming another volume than the one in the drive erases nothing.
        let wrong = format(TapeFormat(name: "ARCLTO8_003", serial: "261207", erase: true), confirmed: "ARCLTO8_001")
        ok = check(!wrong && t.tapes.contains { $0.name == "ARCLTO8_002" } && t.tapes.allSatisfy { $0.name != "ARCLTO8_003" },
                   "an erase confirmed for another tape than the one in the drive is refused") && ok
        let erased = format(TapeFormat(name: "ARCLTO8_003", serial: "261207", erase: true), confirmed: "ARCLTO8_002")
        wait(m, seconds: 10) { exported()["ARCLTO8_003"] != nil }
        ok = check(erased && exported()["ARCLTO8_002"] == nil && exported()["ARCLTO8_003"]?["formatted"] is String
                   && !FileManager.default.fileExists(atPath: export.appendingPathComponent("tapes/ARCLTO8_002.jsonl").path)
                   && t.tapes.contains { $0.name == "ARCLTO8_001" && $0.fileCount == 3 }
                   && ((try? JSONSerialization.jsonObject(with: Data(contentsOf: export.appendingPathComponent("erased.json")))) as? [[String: Any]])?
                        .contains { $0["name"] as? String == "ARCLTO8_002" && $0["renamed"] as? String == "ARCLTO8_003" } == true,
                   "an erased tape leaves the catalogue and the export (erased.json names it); the others stay") && ok
        ok = twoDrives(t, m, tmp: tmp, check: check) && ok
        if !ok { for l in t.log { print("   log: \(l.text)") } }
        return ok
    }

    /// Two simulated drives: Spread (one session per drive, at the same time), Duplicate (every film
    /// on two tapes), Mount / Unmount / Eject and their refusals, a restore waiting for its tape.
    static func twoDrives(_ t: TapeModel, _ m: OffloadModel, tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        guard let lib = t.driver as? FolderTapeDriver else { return check(false, "the simulated library has two drives") }
        ok = check(t.drives.count == 2, "the simulated library has two drives") && ok
        func film(_ name: String, files: Int) -> URL {
            let u = tmp.appendingPathComponent("RAID/\(name)")
            try? FileManager.default.createDirectory(at: u.appendingPathComponent("MASTER"), withIntermediateDirectories: true)
            for i in 0..<files { try? Data(repeating: UInt8(i + 7), count: 300_000).write(to: u.appendingPathComponent("MASTER/clip\(i).mov")) }
            return u
        }
        func settle() { wait(m, seconds: 15) { t.isIdle && t.driveStates.values.allSatisfy { $0.holds != .unknown } } }
        func both(_ condition: () -> Bool) -> Bool { var seen = false; wait(m, seconds: 60) { seen = seen || condition(); return t.jobs.allSatisfy { !$0.phase.isActive } }; return seen }

        // Spread: a blank tape in each drive, two films, one per drive, written at the same time.
        lib.load(nil, in: "0"); lib.load(nil, in: "1")
        t.checkAllDrives(); settle()
        t.addUnit(film("Spread A", files: 4)); t.addUnit(film("Spread B", files: 3))
        wait(m, seconds: 10) { t.units.count == 2 && t.units.allSatisfy { $0.bytes > 0 } }
        t.writeMode = .spread
        let spread = t.writePlan
        ok = check(spread.sessions.count == 2 && Set(spread.sessions.flatMap(\.drives)) == ["0", "1"] && spread.sessions.allSatisfy { $0.units.count == 1 && $0.isReady }
                   && spread.sessions.map(\.tapes[0]).sorted() == ["ARCLTO8_004", "ARCLTO8_005"],
                   "Spread plans one whole film per drive on two new tapes with consecutive names") && ok
        for d in ["0", "1"] { lib.simulate(drive: d, bytesPerSecond: 1_500_000) }
        t.start()
        let together = both { t.jobs.filter { $0.phase.isActive && !$0.phase.isWaiting }.count == 2 }
        for d in ["0", "1"] { lib.simulate(drive: d) }
        let a = t.tapes.first { $0.name == "ARCLTO8_004" }, b = t.tapes.first { $0.name == "ARCLTO8_005" }
        ok = check(together && a != nil && b != nil && (a!.fileCount + b!.fileCount) == 7 && t.units.isEmpty
                   && t.jobs.prefix(2).allSatisfy { if case .sealed = $0.phase { return true }; return false },
                   "Spread: both sessions ran at the same time, each sealed its tape, both catalogued") && ok
        ok = check(t.driveStates.values.allSatisfy { $0.tape != nil } && lib.slot("0") != .empty && lib.slot("1") != .empty,
                   "no tape is ejected after a write") && ok

        // Duplicate: one film on two new tapes at once; archived only when sealed on both.
        lib.load(nil, in: "0"); lib.load(nil, in: "1")
        t.checkAllDrives(); settle()
        t.addUnit(film("Twice", files: 3))
        wait(m, seconds: 10) { t.units.first?.bytes ?? 0 > 0 }
        t.writeMode = .duplicate
        let dup = t.writePlan.sessions.first
        ok = check(dup?.tapes == ["ARCLTO8_006", "ARCLTO8_007"] && dup?.drives.sorted() == ["0", "1"] && dup?.isReady == true,
                   "Duplicate plans the film on two new tapes with consecutive names, one per drive") && ok
        t.start()
        wait(m, seconds: 60) { t.jobs.allSatisfy { !$0.phase.isActive } }
        let one = (try? t.catalog?.files(onTape: "ARCLTO8_006")) ?? [], two = (try? t.catalog?.files(onTape: "ARCLTO8_007")) ?? []
        ok = check(one.count == 3 && two.count == 3 && Set(one.map { "\($0.path)\($0.xxh64 ?? "")" }) == Set(two.map { "\($0.path)\($0.xxh64 ?? "")" })
                   && t.units.isEmpty && t.jobs.first?.kind == .duplicate && t.jobs.first?.sealedEverywhere == ["Twice"]
                   && t.log.contains { $0.text.contains("(on both tapes)") },
                   "Duplicate: sealed on both tapes, the same hashes catalogued for each") && ok

        // Two folders of one name dropped at once (Paul, 2026-12-08): the sheet asks; Merge compares
        // the folders and makes one item; a third whose shared file differs is refused, then renamed.
        do {
            func same(_ parent: String, _ files: [String: UInt8]) -> URL {
                let u = tmp.appendingPathComponent("RAID/\(parent)/Same")
                for (rel, byte) in files {
                    let f = u.appendingPathComponent(rel)
                    try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? Data(repeating: byte, count: 200_000).write(to: f)
                }
                return u
            }
            let sa = same("FILM_A", ["a.mov": 1, "shared.mov": 9]), sb = same("FILM_B", ["b/b.mov": 2, "shared.mov": 9])
            let sc = same("FILM_C", ["shared.mov": 8])
            t.addUnits([sa, sb, sc])
            let first = t.sameName
            ok = check(t.units.count == 1 && first?.folder.path == sb.standardizedFileURL.path && first?.canMerge == true
                       && first?.suggestion == "FILM_B_Same" && t.foldersWaiting == 1,
                       "two folders of one name dropped: the first is listed, the second asks (Merge offered, FILM_B_Same proposed), the third waits") && ok
            t.startMerge()
            wait(m, seconds: 10) { t.sameName?.folder.path == sc.standardizedFileURL.path }
            let merged = t.units.first
            ok = check(t.units.count == 1 && merged?.sources.map(\.path) == [sa.standardizedFileURL.path, sb.standardizedFileURL.path] && merged?.bytes == 600_000,
                       "Merge: one item read from both folders, the shared file counted once") && ok
            t.startMerge()
            wait(m, seconds: 10) { if case .refused = t.mergeState { return true }; return false }
            let refusedMerge: Bool = { if case .refused(let why)? = t.mergeState { return why.contains("shared.mov") }; return false }()
            ok = check(refusedMerge && t.sameName != nil, "a file that differs refuses the merge, with its path, and the sheet stays open") && ok
            try? t.answerSameName(.rename("FILM_C_Same"))
            ok = check(t.sameName == nil && t.units.map(\.name) == ["Same", "FILM_C_Same"] && t.units.last?.pathOnTape == "FILM_C_Same",
                       "Rename: the third folder listed under its new name and tape place") && ok
            t.units = []
        }

        // Mount (read-only), Eject refused while mounted, Unmount, then Eject.
        t.mountReadOnly("0")
        wait(m, seconds: 10) { t.driveStates["0"]?.mount != nil || t.driveStates["0"]?.activity == nil && t.log.last?.level == .error }
        let mounted: Bool = { if case .readOnly? = t.driveStates["0"]?.mount { return true }; return false }()
        let card = t.driveStates["0"].map { t.card($0) }
        var refused = false
        do { try lib.eject(drive: "0", tape: nil) } catch { refused = true }
        t.eject("0")
        ok = check(mounted && card?.kind == .mountedReadOnly && card?.eject.enabled == false && card?.finder.enabled == true && refused && lib.slot("0") != .empty,
                   "Mount is read-only; a mounted tape is never ejected (the card and the driver refuse)") && ok
        t.unmountDrive("0")
        wait(m, seconds: 10) { t.driveStates["0"]?.mount == nil && t.driveStates["0"]?.activity == nil }
        t.eject("0")
        let ejectedName = "ARCLTO8_006"
        wait(m, seconds: 10) { if case .ejected? = t.driveStates["0"]?.holds { return true }; return false }
        ok = check(t.driveStates["0"]?.holds == .ejected(ejectedName) && lib.slot("0") == .ejected(ejectedName)
                   && t.log.contains { $0.text.contains("ejected (still in the drive's mouth") } && (lib.loads["0"] ?? 0) == 0
                   && t.driveStates["0"].map { t.card($0).reload.enabled } == true,
                   "Unmount, then Eject: the cartridge is in the drive's mouth, remembered, Reload offered") && ok

        // A drive another program holds: nothing is done to it.
        lib.holdByOtherProgram("1", owner: "Canister", tape: "OTHER_01")
        t.checkAllDrives()
        wait(m, seconds: 10) { t.driveStates["1"]?.heldBy != nil }
        let held = t.driveStates["1"].map { t.card($0) }
        var heldRefused = false
        do { try lib.eject(drive: "1", tape: nil) } catch { heldRefused = true }
        ok = check(held?.kind == .held && held?.eject.enabled == false && held?.mount.enabled == false && held?.format.enabled == false && heldRefused,
                   "a drive another program holds is left alone (no mount, eject or format)") && ok
        lib.holdByOtherProgram("1", owner: nil)
        t.checkAllDrives(); settle()

        // A restore from a tape that is not in a drive waits for it — drive 0's ejected cartridge is
        // another tape: never loaded back meanwhile — starts once it is in, ejects it after.
        t.writeMode = .single
        func restoreJob(_ query: String, tape: String, to folder: String) -> URL {
            t.query = query
            t.search()
            t.restoreSelection.set(t.results.filter { $0.tape == tape }.map { .init(tape: $0.tape, path: $0.path, isFolder: false) })
            let back = tmp.appendingPathComponent(folder)
            t.restoreSelected(to: back)
            return back
        }
        let loadsBefore = lib.loads["0"] ?? 0
        let back = restoreJob("reel2", tape: "ARCLTO8_001", to: "RESTORED2")
        let waited = t.jobs.first.map { $0.kind == .restore && $0.phase.isWaiting } ?? false
        wait(m, seconds: 3) { false }   // the drives are looked at every second meanwhile
        ok = check(waited && (lib.loads["0"] ?? 0) == loadsBefore && lib.slot("0") == .ejected("ARCLTO8_006") && t.driveStates["0"]?.holds == .ejected("ARCLTO8_006"),
                   "a restore waiting for another tape never loads the ejected cartridge back") && ok
        // The drives are looked at every second, and a drive being looked at refuses a simulated
        // load: insert the tape once the look is over, as an operator would (a load refused here
        // failed the four checks below whenever the two met).
        wait(m, seconds: 10) { t.driveStates["0"]?.isIdle ?? true }
        t.loadSimulated("ARCLTO8_001", in: "0")
        wait(m, seconds: 30) { t.jobs.first.map { !$0.phase.isActive } ?? true }
        ok = check(FileManager.default.fileExists(atPath: back.appendingPathComponent("ProjetExemple/MASTER/reel2.mov").path)
                   && t.jobs.first.map { if case .sealed = $0.phase { return true }; return false } == true && lib.slot("0") == .ejected("ARCLTO8_001"),
                   "a restore waits for its tape, runs once it is inserted, then ejects it") && ok

        // Reload, from the card: loaded on purpose and named.
        t.reload("0")
        wait(m, seconds: 10) { t.driveStates["0"]?.tape != nil }
        ok = check(t.driveStates["0"]?.holds == .tape("ARCLTO8_001") && (lib.loads["0"] ?? 0) == loadsBefore + 1 && lib.ejectedTape(in: "0") == nil,
                   "Reload loads the ejected cartridge back and names it") && ok
        // Ejected again: a restore asking for that very tape loads it back itself (a retry).
        t.eject("0")
        wait(m, seconds: 10) { t.driveStates["0"]?.holds == .ejected("ARCLTO8_001") }
        // This time a whole folder, ticked while browsing the tape (Find & restore shows its folders).
        t.openTape("ARCLTO8_001", at: "ProjetExemple")
        wait(m, seconds: 10) { t.trees["ARCLTO8_001"] != nil }
        let master = t.trees["ARCLTO8_001"]?.folders(in: "ProjetExemple").first
        ok = check(master?.path == "ProjetExemple/MASTER" && master?.files == 3 && t.trees["ARCLTO8_001"]?.files(in: "ProjetExemple").isEmpty == true,
                   "a tape opened in Find & restore shows its folders, each with its size and files") && ok
        t.toggle(.init(tape: "ARCLTO8_001", path: "ProjetExemple/MASTER", isFolder: true))
        ok = check(t.selectionSummary.files == 3 && t.restoreSelection.state(tape: "ARCLTO8_001", path: "ProjetExemple/MASTER/reel1.mov", isFolder: false) == .inherited
                   && t.restoreSelection.state(tape: "ARCLTO8_001", path: "ProjetExemple", isFolder: true) == .partial,
                   "a folder ticked covers its files; the folder above shows it partly ticked") && ok
        let backAgain = tmp.appendingPathComponent("RESTORED2b")
        t.restoreSelected(to: backAgain)
        ok = check(t.jobs.first?.restorePaths == ["ProjetExemple/MASTER"] && t.jobs.first?.restoreFiles.count == 3 && t.restoreSelection.isEmpty,
                   "the restore reads the folder whole (one path), counting its 3 files") && ok
        wait(m, seconds: 30) { t.jobs.first.map { !$0.phase.isActive } ?? true }
        ok = check((0..<3).allSatisfy { FileManager.default.fileExists(atPath: backAgain.appendingPathComponent("ProjetExemple/MASTER/reel\($0).mov").path) }
                   && t.jobs.first.map { if case .sealed = $0.phase { return true }; return false } == true
                   && (lib.loads["0"] ?? 0) == loadsBefore + 2 && lib.slot("0") == .ejected("ARCLTO8_001"),
                   "a restore asking for the tape ejected in a drive loads it back, restores the folder whole, ejects it") && ok
        t.closeTape()

        // A restore from a tape mounted to browse: the mount is handed over (unmounted under the
        // restore's own claim), the files restored from one ejecting mount, the drive found empty.
        t.mountReadOnly("1")
        wait(m, seconds: 10) { t.driveStates["1"]?.mount != nil }
        let browsing: Bool = { if case .readOnly? = t.driveStates["1"]?.mount { return true }; return false }()
        t.query = "clip2"
        t.search()
        t.restoreSelection.set(t.results.filter { $0.tape == "ARCLTO8_007" }.map { .init(tape: $0.tape, path: $0.path, isFolder: false) })
        let back3 = tmp.appendingPathComponent("RESTORED3")
        t.restoreSelected(to: back3)
        wait(m, seconds: 30) { t.jobs.first.map { !$0.phase.isActive } ?? true }
        ok = check(browsing && FileManager.default.fileExists(atPath: back3.appendingPathComponent("Twice/MASTER/clip2.mov").path)
                   && t.jobs.first.map { if case .sealed = $0.phase { return true }; return false } == true
                   && lib.slot("1") == .ejected("ARCLTO8_007") && t.driveStates["1"]?.holds == .ejected("ARCLTO8_007") && t.driveStates["1"]?.mount == nil
                   && !t.log.contains { $0.text.contains("runs another job") },
                   "a restore from a tape mounted to browse takes the mount over, restores, ejects") && ok

        // Two tapes, one in each drive, restored into one folder: one after the other, never at once
        // (Fable's review, 2026-12-08: their ascmhl/ generations would overwrite each other).
        t.query = "MASTER"
        t.search()
        t.restoreSelection.set(t.results.filter { ($0.tape == "ARCLTO8_001" && $0.path.hasSuffix("reel0.mov")) || ($0.tape == "ARCLTO8_007" && $0.path.hasSuffix("clip1.mov")) }
                                        .map { .init(tape: $0.tape, path: $0.path, isFolder: false) })
        let pair = t.restoreSelection.tapes
        let back4 = tmp.appendingPathComponent("RESTORED4")
        t.restoreSelected(to: back4)
        let restores = t.jobs.filter { $0.kind == .restore && $0.destination == back4 }
        let oneAtATime = restores.filter { $0.phase == .restoring }.count == 1
        wait(m, seconds: 60) { restores.allSatisfy { !$0.phase.isActive } }
        ok = check(pair == ["ARCLTO8_001", "ARCLTO8_007"] && restores.count == 2 && oneAtATime
                   && restores.allSatisfy { if case .sealed = $0.phase { return true }; return false },
                   "two tapes restored into one folder run one after the other, each verified") && ok

        // A tape written elsewhere (Canister, another Mac), never catalogued here: inserted, its
        // contents read on a click (the card offers it), then restored like any other.
        let foreign = lib.library.appendingPathComponent("ARCLTO8_099")
        for i in 0..<2 {
            let u = foreign.appendingPathComponent("OLD_FILM/RUSHES/old\(i).mov")
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(repeating: UInt8(40 + i), count: 120_000).write(to: u)
        }
        wait(m, seconds: 10) { t.driveStates["1"]?.isIdle ?? true }
        t.loadSimulated("ARCLTO8_099", in: "1")
        t.checkDrives(["1"])
        wait(m, seconds: 10) { t.driveStates["1"]?.tape == "ARCLTO8_099" && t.driveStates["1"]?.activity == nil }
        let offered = t.driveStates["1"].map { t.card($0).mount.enabled } == true && !t.tapes.contains { $0.name == "ARCLTO8_099" }
        t.readContents("1")
        wait(m, seconds: 20) { t.readStatus["1"] == nil && t.driveStates["1"]?.activity == nil && t.tapes.contains { $0.name == "ARCLTO8_099" } }
        ok = check(offered && t.tapes.first { $0.name == "ARCLTO8_099" }?.fileCount == 2 && t.browseTape == "ARCLTO8_099"
                   && t.driveStates["1"]?.holds == .tape("ARCLTO8_099") && t.driveStates["1"]?.mount == nil,
                   "a tape not in the catalogue is read on a click (read-only), catalogued and opened in Find & restore") && ok
        t.toggle(.init(tape: "ARCLTO8_099", path: "OLD_FILM", isFolder: true))
        let back5 = tmp.appendingPathComponent("RESTORED5")
        t.restoreSelected(to: back5)
        wait(m, seconds: 30) { t.jobs.first.map { !$0.phase.isActive } ?? true }
        ok = check(FileManager.default.fileExists(atPath: back5.appendingPathComponent("OLD_FILM/RUSHES/old1.mov").path)
                   && t.jobs.first.map { if case .sealed = $0.phase { return true }; return false } == true,
                   "the tape read here restores like any other") && ok
        t.closeTape()
        return ok
    }

    /// ARRIRAW card sealed on RAID + NAS → Create HDE (a stand-in transcoder) → HDE copied and sealed on the NAS.
    static func hdeFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let fake = tmp.appendingPathComponent("arrirawhde")
        try? """
        #!/bin/bash
        in=""; out=""; rep=""; prev=""
        for a in "$@"; do case "$prev" in -i) in="$a";; -o) out="$a";; -r) rep="$a";; esac; prev="$a"; done
        for f in "$in"/*_a*.mxf; do b=$(basename "$f"); head -c 600 "$f" > "$out/${b/_a/_h}"; echo "encoded ${b/_a/_h}"; done
        echo '{}' > "$rep"
        """.write(to: fake, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        ARRIHDE.override = fake
        defer { ARRIHDE.override = nil }

        let card = tmp.appendingPathComponent("A_0007_1Q2X")
        try? FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        for i in 1...2 { try? Data(repeating: UInt8(i), count: 1000).write(to: card.appendingPathComponent("A_0007C00\(i)_261201_101500_a1Q2X.mxf")) }
        let raid = tmp.appendingPathComponent("RAID4"), nas = tmp.appendingPathComponent("NAS4")
        for d in [raid, nas] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        var s = AppSettings(); s.project.name = "HDE"; s.preset.pictureReport = false
        let m = OffloadModel(settings: s, persist: false, journal: nil)
        m.reportsFolder = tmp.appendingPathComponent("Reports4")
        m.addDestination(raid, kind: .raid); m.addDestination(nas, kind: .nas)
        m.addSourceFolder(card, mode: .offload)
        m.startPending(.offload)
        wait(m, seconds: 30) { !m.jobs.contains(where: \.isActive) }
        guard let job = m.jobs.first, job.state == .sealed else { return check(false, "ARRIRAW card sealed") }
        ok = check(m.canCreateHDE(job), "a sealed ARRIRAW card offers Create HDE") && ok
        m.createHDE(job)
        wait(m, seconds: 60) { job.hde == "done" && !m.jobs.contains(where: \.isActive) && m.jobs.count == 2 }
        let hdeJob = m.jobs.first
        ok = check(job.hde == "done" && hdeJob?.label == "A_0007_1Q2X_HDE" && hdeJob?.state == .sealed, "HDE encoded once and copied, sealed, to the NAS") && ok
        let onNas = nas.appendingPathComponent("HDE/DAY01_\(FolderTemplate.format(ShootDate.date(for: Date(), rolloverHour: 4), "yyMMdd"))/CAMERA/A_0007_1Q2X_HDE/A_0007C001_261201_101500_h1Q2X.mxf")
        ok = check(FileManager.default.fileExists(atPath: onNas.path), "HDE clip on the NAS next to the ARRIRAW card") && ok
        ok = check(FileManager.default.fileExists(atPath: raid.appendingPathComponent("HDE/DAY01_\(FolderTemplate.format(ShootDate.date(for: Date(), rolloverHour: 4), "yyMMdd"))/CAMERA/A_0007_1Q2X/A_0007C001_261201_101500_a1Q2X.mxf").path),
                   "ARRIRAW originals kept") && ok
        ok = check(!m.canCreateHDE(job), "HDE is never encoded twice") && ok
        return ok
    }

    /// A project that offloads ARRIRAW as HDE: the card goes to RAID + NAS as HDE only, encoded once
    /// (a stand-in transcoder that writes every -o and its own MHL, md5), read back, sealed, certified.
    static func hdeOffloadFlow(tmp: URL, check: (Bool, String) -> Bool) -> Bool {
        var ok = true
        let fm = FileManager.default
        let fake = tmp.appendingPathComponent("arrirawhde-offload")
        try? #"""
        #!/bin/bash
        outs=()
        while [ $# -gt 0 ]; do case "$1" in -r) rep="$2"; shift 2;; -i) in="$2"; shift 2;; -o) outs+=("$2"); shift 2;; *) shift;; esac; done
        items=""
        for f in "$in"/*_a????.mxf; do
          b=$(basename "$f"); h=$(echo "$b" | sed -E 's/_a(....)\.mxf$/_h\1.mxf/')
          echo "Transcoding file (1/1) $f to ${outs[0]}/$h"
          for o in "${outs[@]}"; do mkdir -p "$o"; head -c 600 "$f" > "$o/$h"; done
          [ -n "$items" ] && items="$items,"; items="$items{\"input\":\"$f\",\"output\":\"${outs[0]}/$h\",\"status\":\"done\"}"
        done
        for o in "${outs[@]}"; do
          for f in "$in"/*.ale; do [ -f "$f" ] && sed -E 's/_a([0-9A-Za-z]{4})/_h\1/g' "$f" > "$o/$(basename "$f")"; done
          mkdir -p "$o/ascmhl"
          { echo '<?xml version="1.0" encoding="UTF-8"?><hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0"><creatorinfo><creationdate>2026-12-09T17:31:06+00:00</creationdate><hostname>t</hostname><tool version="9.9">arrirawhde</tool></creatorinfo><processinfo><process>in-place</process></processinfo><hashes>'
            for f in "$o"/*; do [ -f "$f" ] && echo "<hash><path size=\"$(stat -f %z "$f")\">$(basename "$f")</path><md5 action=\"original\" hashdate=\"2026-12-09T17:31:06+00:00\">$(md5 -q "$f")</md5></hash>"; done
            echo '</hashes></hashlist>'; } > "$o/ascmhl/0001_x.mhl"
          printf '<?xml version="1.0" encoding="UTF-8"?><ascmhldirectory xmlns="urn:ASC:MHL:DIRECTORY:v2.0"><hashlist sequencenr="1"><path>0001_x.mhl</path></hashlist></ascmhldirectory>' > "$o/ascmhl/ascmhl_chain.xml"
        done
        echo "{\"items\":[$items]}" > "$rep"
        echo "Job done, files total/processed/errors: 2/2/0"
        """#.write(to: fake, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        ARRIHDE.override = fake
        defer { ARRIHDE.override = nil }

        // As on a real card: the clips in the reel folder (the stand-in writes no C4 in its chain, so its
        // MHL must not share the destination's root history; ARRI's real one does: HDEOffloadTests).
        let card = tmp.appendingPathComponent("DW0002_1I7H")
        let reel = card.appendingPathComponent("DW0002_1I7H")
        try? fm.createDirectory(at: reel, withIntermediateDirectories: true)
        for i in 1...2 { try? Data(repeating: UInt8(i), count: 1500).write(to: reel.appendingPathComponent("DW0002C00\(i)_251020_111956_a1I7H.mxf")) }
        try? Data("DW0002C001_251020_111956_a1I7H.mxf\n".utf8).write(to: reel.appendingPathComponent("DW0002_1I7H_AVID.ale"))
        let raid = tmp.appendingPathComponent("RAID5"), nas = tmp.appendingPathComponent("NAS5")
        for d in [raid, nas] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        var s = AppSettings(); s.project.name = "HDEOFF"; s.preset.pictureReport = false
        s.preset.algorithms = [.md5]            // the stand-in hashes with md5 -q
        s.preset.hdeOffload = true
        let m = OffloadModel(settings: s, persist: false, journal: nil)
        m.reportsFolder = tmp.appendingPathComponent("Reports5")
        m.addDestination(raid, kind: .raid); m.addDestination(nas, kind: .nas)
        m.addSourceFolder(card, mode: .offload)
        ok = check(m.sources.contains { m.offloadsAsHDE($0) }, "an ARRIRAW card (two-letter camera index) is marked → HDE") && ok
        m.startPending(.offload)
        wait(m, seconds: 30) { !m.jobs.contains(where: \.isActive) }
        guard let job = m.jobs.first else { return check(false, "HDE offload job") }
        ok = check(job.hdeOffload && job.state == .sealed, "ARRIRAW card offloaded as HDE, sealed on RAID and NAS (\(job.state))") && ok
        let day = "HDEOFF/DAY01_\(FolderTemplate.format(ShootDate.date(for: Date(), rolloverHour: 4), "yyMMdd"))/CAMERA/DW0002_1I7H"
        for d in [raid, nas] {
            let folder = d.appendingPathComponent(day)
            let names = (try? fm.contentsOfDirectory(atPath: folder.appendingPathComponent("DW0002_1I7H").path)) ?? []
            ok = check(names.contains("DW0002C001_251020_111956_h1I7H.mxf") && !names.contains { $0.contains("_a1I7H.mxf") },
                       "\(d.lastPathComponent) holds the HDE only (\(names.sorted()))") && ok
            ok = check((try? MHLVerifier.verify(root: folder).isClean) == true, "\(d.lastPathComponent) checks out against its seal") && ok
        }
        let json = job.certificate.map { $0.deletingPathExtension().appendingPathExtension("json") }
        let cert = json.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        ok = check(cert.contains("\"transcode\"") && cert.contains("encodedFrom"), "the certificate records ARRIRAW → HDE") && ok
        ok = check(!m.canCreateHDE(job), "no Create HDE on a card offloaded as HDE") && ok
        return ok
    }
}
