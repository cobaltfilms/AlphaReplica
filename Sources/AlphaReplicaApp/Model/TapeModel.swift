import Foundation
import SwiftUI
import AppKit
import ReplicaEngine
import ReplicaKit
import ReplicaTape
import ReplicaReports

/// The TAPE workspace: catalogue, planning, writing sessions, restore, Cockpit.
@MainActor
final class TapeModel: ObservableObject {
    unowned let app: OffloadModel
    /// The real catalogue (with LTFS drives).
    let realCatalogURL: URL
    private var openedCatalog: TapeCatalog?
    /// The catalogue in use: the real one, or with the simulated library the library's own, as
    /// `replica --simulated` does — a simulated tape never enters the real catalogue or its export.
    var catalogURL: URL {
        if let f = driver as? FolderTapeDriver { return FolderTapeDriver.catalogueURL(library: f.library) }
        return realCatalogURL
    }
    /// Where the catalogue is exported: Settings › Tape's folder (Cockpit reads it), or the simulated
    /// library's own.
    var exportFolder: URL {
        if let f = driver as? FolderTapeDriver { return FolderTapeDriver.exportURL(library: f.library) }
        return URL(fileURLWithPath: settings.exportFolder, isDirectory: true)
    }
    /// The catalogue, once `openCatalogue` has opened it (away from the main thread: a catalogue of
    /// an earlier version is brought up to date first). nil while it opens, or when it could not be
    /// opened (`catalogueProblem`); an action that needs it says so (`catalogueFor`).
    var catalog: TapeCatalog? {
        guard let c = openedCatalog, c.url == catalogURL else { return nil }
        return c
    }
    /// The catalogue being opened in the background (nil when none is).
    private var openingCatalogue: URL?
    /// What the catalogue is doing, shown in the TAPE pane: opening, or updating its paths.
    @Published var catalogueStatus: String?
    /// Why the catalogue could not be opened, or its paths could not be updated: shown in the TAPE
    /// pane (and logged) until it works.
    @Published var catalogueProblem: String?
    @Published var tapes: [TapeCatalog.Tape] = []
    @Published var query = ""
    @Published var results: [TapeCatalog.FileRow] = []
    @Published var selected: Set<String> = []          // "tape\u{1}path"
    @Published var units: [TapeSession.Unit] = []
    @Published var compositions: [CockpitBridge.Composition] = []
    @Published var fromComposition: CockpitBridge.Composition?
    @Published var preflight: [PreflightCheck] = []
    @Published var loadedTape: String?
    /// What the loaded tape itself says it has room for (its free space less the index reserve),
    /// when it was read; the plan uses it rather than the catalogue, which may not know the tape.
    @Published var loadedTapeFree: UInt64?
    /// The drives LTFS listed the last time it could (it lists none while a drive is held: the list is
    /// kept, and a held drive another program uses is added from the process list).
    @Published var drives: [TapeDrive] = []
    /// Drives held now, by drive: who holds them (shown beside the drive, which stays listed).
    @Published var drivesHeld: [String: String] = [:]
    /// A tape the drive can format: blank, or an LTFS volume (`loadedTape`).
    @Published var tapeInDrive = false
    @Published var driveStatus = "Not checked"
    @Published var log: [TransferJob.LogLine] = []
    @Published var busy: String?
    @Published var progress: CopyProgress?
    /// The whole session: written and read back, across its items (the plan's bar and the status line).
    @Published var sessionProgress: TapeSessionProgress?
    /// The last session, kept after it ends so its chart can still be read.
    @Published var lastSession: TapeSessionProgress?
    /// Samples the session every 2 s, so a drive that stands still shows as zero on the chart.
    private var sessionTicker: Timer?
    @Published var lastLabel: URL?
    /// Only for the simulated library: what to put in the drive.
    @Published var simulatedLoad: String?

    // Maintenance: hardware and software around the drives.
    @Published var hardware: [TapeHardware] = []
    @Published var components: Components?
    @Published var latest: Components.Latest?
    let firmware = FirmwareCatalog.current()

    private var driver: TapeDriver
    private var session: TapeSession?

    /// `openCatalogueNow`: opened before `init` returns (snapshots, whose catalogue is new and small);
    /// otherwise in the background.
    init(app: OffloadModel, catalogURL: URL = TapeCatalog.defaultURL, openCatalogueNow: Bool = false) {
        self.app = app
        self.realCatalogURL = catalogURL
        self.driver = Self.makeDriver(app.settings.tape)
        if openCatalogueNow {
            do { openedCatalog = try TapeCatalog(url: self.catalogURL) } catch { catalogueProblem = "\(error)" }
            reloadTapes()
        } else {
            openCatalogue()
        }
    }

    /// Opens the catalogue away from the main thread (a catalogue of an earlier version gets its new
    /// tables first, and another writer may hold it for a while), then, still in the background:
    /// merges paths stored decomposed (`mergeDecomposedPaths`, on a connection of its own, so the
    /// pane keeps reading meanwhile; a copy of the file is taken first) and adds rows a session
    /// sealed but could not catalogue. A failure is shown in the TAPE pane and logged; the next
    /// action that needs the catalogue tries again.
    func openCatalogue() {
        let url = catalogURL
        if catalog != nil || openingCatalogue == url { return }
        openingCatalogue = url
        catalogueStatus = "Opening the tape catalogue…"
        Task.detached(priority: .userInitiated) {
            let r = Result { try TapeCatalog(url: url) }
            let merge = (try? r.get().hasPathsToMerge()) ?? false
            await MainActor.run { self.catalogueOpened(r, url: url, merge: merge) }
        }
    }

    private func catalogueOpened(_ r: Result<TapeCatalog, Error>, url: URL, merge: Bool) {
        guard openingCatalogue == url else { return }   // the driver changed meanwhile
        openingCatalogue = nil
        switch r {
        case .failure(let e):
            catalogueStatus = nil
            catalogueProblem = "The tape catalogue cannot be opened (\(e)): nothing is written, formatted or restored until it can. \(url.path)"
            say(catalogueProblem!, .error)
            reloadTapes()
        case .success(let c):
            openedCatalog = c
            catalogueProblem = nil
            catalogueStatus = nil
            reloadTapes()
            if merge { mergeCataloguePaths(url) }
            // Rows a session sealed but could not catalogue (the CLI may hold the catalogue a while).
            Task.detached(priority: .utility) {
                let n = (try? c.addPending()) ?? 0
                if n > 0 { await MainActor.run { self.reloadTapes() } }
            }
        }
    }

    /// Paths an earlier version stored decomposed — a catalogue of 0.2, or rows AlphaReplica 0.2.8
    /// added since (on another Mac's CLI, say) — merged into NFC in the background.
    private func mergeCataloguePaths(_ url: URL) {
        catalogueStatus = "Updating the tape catalogue…"
        say("Updating the tape catalogue: paths stored in another Unicode form are merged (a copy of the file is taken first).")
        Task.detached(priority: .utility) {
            let r = Result { try TapeCatalog(url: url).mergeDecomposedPaths() }
            await MainActor.run {
                guard url == self.catalogURL else { return }
                self.catalogueStatus = nil
                switch r {
                case .success(let m):
                    if m.rows > 0 {
                        self.say("The tape catalogue's paths are now in one Unicode form (\(m.rows) rows); the file as it was is kept as \(m.copy?.lastPathComponent ?? "a copy").")
                        self.reloadTapes()
                        self.export()   // the export says the same paths
                    } else {
                        self.say("The tape catalogue is up to date.")
                    }
                case .failure(let e):
                    self.catalogueProblem = "The tape catalogue's paths could not be updated (\(e)). It is used as it is; they are updated at the next launch."
                    self.say(self.catalogueProblem!, .warning)
                }
            }
        }
    }

    /// The catalogue for an action that needs it; nil — said in the log, and opened again — when it
    /// is still opening or could not be opened.
    func catalogueFor(_ action: String) -> TapeCatalog? {
        if let c = catalog { return c }
        let why = openingCatalogue != nil ? "the tape catalogue is still opening, try again in a moment"
                                          : "the tape catalogue is not open (\(catalogueProblem ?? "not opened yet"))"
        say("\(action): \(why). Nothing was done.", .error)
        openCatalogue()
        return nil
    }

    static func makeDriver(_ s: TapeSettings) -> TapeDriver {
        s.driver == "simulated" ? FolderTapeDriver(library: URL(fileURLWithPath: s.simulatedLibrary, isDirectory: true)) : LTFSDriver()
    }

    var settings: TapeSettings { app.settings.tape }
    var isSimulated: Bool { driver is FolderTapeDriver }
    var pad: Int? { settings.padDigits > 0 ? settings.padDigits : nil }

    func driverChanged() {
        driver = Self.makeDriver(settings)
        loadedTape = nil
        reloadTapes()   // the other catalogue (real or simulated)
        openCatalogue()
        refreshDrive()
    }

    /// The session log on disk too (~/Library/Logs/AlphaReplica/tape-<day>.log): why a session
    /// stopped must survive quitting the app. Nil in tests and snapshots.
    var logFolder: URL?

    func say(_ text: String, _ level: TransferJob.LogLine.Level = .info) {
        let now = Date()
        log.append(.init(date: now, text: text, level: level))
        guard let folder = logFolder else { return }
        let day = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withFullDate])
        let stamp = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withInternetDateTime])
        let mark = level == .error ? "ERROR " : level == .warning ? "WARN  " : ""
        let line = Data("\(stamp) \(mark)\(text)\n".utf8)
        let url = folder.appendingPathComponent("tape-\(day).log")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd(); try? h.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }

    // MARK: Catalogue

    func reloadTapes() { tapes = (try? catalog?.tapes()) ?? [] }

    func search() {
        results = (try? catalog?.search(query, limit: 1000)) ?? []
        selected = selected.filter { key in results.contains { "\($0.tape)\u{1}\($0.path)" == key } }
    }

    func importCanister(_ folder: URL) {
        guard let catalog = catalogueFor("Canister import") else { return }
        busy = "Importing Canister catalogues…"
        let pad = self.pad
        Task.detached(priority: .userInitiated) {
            let r = Result { try CanisterImport.run(canisterFolder: folder, into: catalog, padDigits: pad) }
            await MainActor.run {
                self.busy = nil
                switch r {
                case .success(let s):
                    self.say("Canister: \(s.tapes.count) tapes, \(s.files) files, \(s.hashLists) hash lists" +
                             (s.filesWithoutSize > 0 ? " (\(s.filesWithoutSize) files without a size: no hash list mentions them)" : ""))
                    self.reloadTapes()
                    self.export()
                case .failure(let e): self.say("Canister import failed: \(e)", .error)
                }
            }
        }
    }

    func export() {
        guard let catalog = catalogueFor("Export") else { return }
        let folder = exportFolder
        Task.detached(priority: .utility) { _ = try? CatalogExport.exportAll(catalog: catalog, to: folder) }
    }

    // MARK: Drive

    func refreshDrive() {
        // Never while this app writes, formats or restores: the drive is in use.
        guard session == nil, busy == nil else { return }
        let d = driver, drive = settings.drive, sim = isSimulated
        if let f = d as? FolderTapeDriver { f.load(simulatedLoad, in: drive) }
        driveStatus = "Checking…"
        tapeInDrive = false
        Task.detached(priority: .userInitiated) {
            let checks = d.preflight()
            // LTFS lists drives by opening each one: never while another program (Canister) or
            // another AlphaReplica holds one. The held drives are named from the process list.
            let busy = sim ? [:] : LTFSDriver.busyDrives()
            let listed: [TapeDrive]? = busy.isEmpty ? (try? d.drives()) : nil
            var held: [String: String] = [:]
            for (id, b) in busy { held[id] = d.holder(of: id).map(\.description) ?? (b.owner == "AlphaReplica" ? "this AlphaReplica" : b.owner) }
            let heldNow = held
            // tapeInfo leaves a mount of this app's, or one another living process (an AlphaReplica
            // writing) started, as it is; it unmounts a mount an AlphaReplica that quit or crashed
            // left (said in the log).
            let tape: Result<TapeInfo?, Error> = Result { try d.tapeInfo(in: drive) }
            await MainActor.run {
                self.preflight = checks
                // The last full list stays (LTFS lists nothing while a drive is held); a held drive it
                // did not list is added, and each held one is marked.
                var list = listed ?? self.drives
                for id in busy.keys.sorted() where !list.contains(where: { $0.id == id }) { list.append(TapeDrive(id: id, model: "", serial: "")) }
                self.drives = list.sorted { (Int($0.id) ?? Int.max, $0.id) < (Int($1.id) ?? Int.max, $1.id) }
                self.drivesHeld = heldNow
                if case .success(let t?) = tape, t.unmountedLeftover {
                    self.say("Drive \(drive): unmounted a tape an earlier AlphaReplica left mounted.", .warning)
                }
                switch tape {
                case .success(let t):
                    self.loadedTape = t?.name; self.loadedTapeFree = t?.usableFree; self.tapeInDrive = true
                    self.driveStatus = t.map { "\($0.name) in drive \(drive)" } ?? "Blank or not LTFS in drive \(drive): formatting destroys it"
                case .failure(let e): self.loadedTape = nil; self.loadedTapeFree = nil; self.driveStatus = "\(e)"
                }
            }
        }
    }

    /// Picks the drive TAPE works with (kept in the settings) and looks at what it holds.
    func selectDrive(_ id: String) {
        guard id != settings.drive, busy == nil, session == nil else { return }
        app.settings.tape.drive = id
        loadedTape = nil
        refreshDrive()
    }

    /// Formats (or erases) the tape in the drive, then records it in the catalogue. `confirmed` is
    /// the volume the operator typed to erase (nil: a blank tape): the tape is read again under the
    /// drive's claim, and formatted only if it is that one. An erased tape's old catalogue entries
    /// are dropped: its files are gone.
    func format(_ f: TapeFormat, confirmed: String?, done: @escaping (Error?) -> Void) {
        guard busy == nil, session == nil else { return }
        // Never formatted without the catalogue: it must forget what the tape held and record its
        // format date (the CLI stops the same way).
        guard let catalog = catalogueFor(confirmed.map { "Erasing \($0)" } ?? "Formatting \(f.name)") else {
            done(TapeError("The tape catalogue is not open: nothing was formatted."))
            return
        }
        let d = driver, drive = settings.drive, gen = settings.generation
        busy = confirmed.map { "Erasing \($0)" } ?? "Formatting \(f.name)"
        say(confirmed.map { "Erasing \($0) in drive \(drive) as \(f.name)…" } ?? "Formatting the tape in drive \(drive) as \(f.name)…")
        Task.detached(priority: .userInitiated) {
            // The catalogue gets the tape and its format date; an erased tape's entries go.
            let r = Result { try TapeFormatting.format(f, drive: drive, driver: d, catalog: catalog, generation: gen, confirmed: confirmed) }
            await MainActor.run {
                self.busy = nil
                switch r {
                case .success(let warnings):
                    self.say("\(f.name) formatted (serial \(f.serial)\(f.netflix ? ", no compression" : "")).")
                    for w in warnings { self.say(w, .warning) }
                    self.simulatedLoad = f.name
                    self.reloadTapes()
                    self.export()
                    self.refreshDrive()
                    done(nil)
                case .failure(let e):
                    self.say("Format failed: \(e)", .error)
                    self.refreshDrive()   // the screen may be showing an earlier tape: read the drive again
                    done(e)
                }
            }
        }
    }

    // MARK: Maintenance

    func refreshMaintenance() {
        Task.detached(priority: .utility) {
            let hw = TapeHardware.inventory()
            let comps = Components.detect()
            await MainActor.run { self.hardware = hw; self.components = comps }
            let l = await Components.latest()
            await MainActor.run { self.latest = l }
        }
    }

    @Published var installing: String?

    /// Download macFUSE's release, check its SHA-256 and its signature (macFUSE's team), keep it
    /// quarantined, open it. Anything that fails a check — an unsigned image included — is not opened.
    func installMacFUSE() {
        guard let dmg = latest?.macFUSEDownload else { return }
        installing = "Downloading \(dmg.lastPathComponent)…"
        Task {
            do {
                let d = try await MacFUSEInstaller.download(dmg: dmg)
                installing = nil
                guard case .verified = d.signature else { return }   // download() keeps nothing else
                say("macFUSE: \(d.summary). Run the installer, approve the extension in System Settings › Privacy & Security, then restart.")
                NSWorkspace.shared.open(d.dmg)
            } catch {
                installing = nil
                say("macFUSE: \(error)", .error)
            }
        }
    }

    // MARK: Units and plan

    func addUnit(_ url: URL) {
        guard !units.contains(where: { $0.source == url }) else { return }
        let name = url.lastPathComponent
        do { try TapePath.validate(name) } catch { say("\(url.path): \(error)", .error); return }
        guard TapePath.isAllowed(source: url, roots: settings.archiveRoots) else {
            say("\(url.path) is outside the folders this Mac archives from (TAPE › Settings › Archive only from).", .error)
            return
        }
        units.append(TapeSession.Unit(name: name, source: url, pathOnTape: name, bytes: 0))
        Task.detached(priority: .utility) {
            let size = OffloadModel.folderSize(url)
            await MainActor.run { if let i = self.units.firstIndex(where: { $0.source == url }) { self.units[i].bytes = size } }
        }
    }

    /// A composition from Cockpit decides what is read and where it lands on the tape, so every
    /// item is checked: an absolute source folder (inside the allowed folders, when there are
    /// any) and a plain relative tape path. One bad item refuses the whole composition.
    func use(_ c: CockpitBridge.Composition) {
        var planned: [TapeSession.Unit] = []
        var problems: [String] = []
        for item in c.items {
            do {
                let source = try TapePath.source(item.path)
                let onTape = try TapePath.validate(item.pathOnTape ?? source.lastPathComponent)
                guard TapePath.isAllowed(source: source, roots: settings.archiveRoots) else {
                    throw TapePath.Refusal("\(source.path) is outside the folders this Mac archives from")
                }
                planned.append(TapeSession.Unit(name: item.name, source: source, pathOnTape: onTape, bytes: item.bytes))
            } catch {
                problems.append("\(item.name): \(error)")
            }
        }
        guard problems.isEmpty else {
            say("Composition “\(c.name)” refused, nothing was planned:", .error)
            for p in problems { say("✗ \(p)", .error) }
            return
        }
        fromComposition = c
        units = planned
        say("Composition “\(c.name)”\(c.author.map { " by \($0)" } ?? ""): \(c.items.count) items, \(ByteCount.format(c.bytes))")
        for u in planned { say("  \(u.source.path) → tape:/\(u.pathOnTape)") }
    }

    func nextNewTapeName(_ n: Int) -> String {
        let prefix = settings.newTapePrefix
        let used = tapes.compactMap { t -> Int? in t.name.hasPrefix(prefix) ? Int(t.name.dropFirst(prefix.count).prefix { $0.isNumber }) : nil }
        let next = (used.max() ?? 0) + 1 + n
        let digits = max(settings.padDigits, 1)
        return prefix + String(format: "%0\(digits)d", next)
    }

    /// The loaded tape first (if it has room), then new tapes. The loaded tape's room is what the
    /// tape itself reported when it was read; the catalogue's count only when the tape was not read
    /// (a tape the catalogue does not know may be full).
    var plan: TapePlanner.Plan {
        var available: [TapePlanner.Tape] = []
        if let t = loadedTape, let free = loadedTapeFree {
            available.append(.init(name: t, free: free))
        } else if let t = loadedTape, let known = tapes.first(where: { $0.name == t }) {
            let usable = UInt64(Double(known.capacity > 0 ? known.capacity : LTOGeneration.capacity[settings.generation] ?? 0) * (1 - LTOGeneration.indexReserve))
            available.append(.init(name: t, free: usable > known.used ? usable - known.used : 0))
        } else if let t = loadedTape {
            available.append(.init(name: t, free: LTOGeneration.usable(settings.generation)))
        }
        let firstNewIsLoadedBlank = loadedTape == nil && driveStatus.hasPrefix("Blank")
        return TapePlanner.plan(units: units.map { .init(id: $0.name, bytes: $0.bytes) }, tapes: available,
                                newTapeCapacity: LTOGeneration.usable(settings.generation),
                                newTapeName: { self.nextNewTapeName($0) }, step: firstNewIsLoadedBlank ? 10_000_000_000 : 10_000_000_000)
    }

    /// The assignment that can be written now: the one for the tape in the drive (or a blank tape for the first new one).
    var writableNow: TapePlanner.Assignment? {
        let p = plan
        if let t = loadedTape { return p.assignments.first { $0.tape == t } }
        if driveStatus.hasPrefix("Blank") { return p.assignments.first { $0.isNew } }
        return nil
    }

    // MARK: Session

    func write() {
        guard let a = writableNow, session == nil, let catalog = catalogueFor("Writing \(writableNow?.tape ?? "")") else { return }
        let chosen = units.filter { a.units.contains($0.name) }
        let s = TapeSession(driver: driver, catalog: catalog)
        s.holdFullSpeed = settings.fullSpeed
        session = s
        busy = "Writing \(a.tape)"
        sessionProgress = TapeSessionProgress(tape: a.tape, items: chosen.map { .init(name: $0.name, bytes: $0.bytes) },
                                              alreadyUsed: tapes.first { $0.name == a.tape }?.used ?? 0)
        sessionTicker?.invalidate()
        sessionTicker = Timer.scheduledTimer(withTimeInterval: TapeSessionProgress.pointInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessionProgress?.tick() }
        }
        let drive = settings.drive, gen = settings.generation
        // TAPE has no project: COPY's checksums and the operator in the preferences.
        var opts = app.settings.copyPreset.copyOptions(authors: app.author(for: .copy).map { [$0] } ?? [])
        opts.incremental = true
        say("Session: \(chosen.count) item\(chosen.count == 1 ? "" : "s") → \(a.tape)\(a.isNew ? " (new tape)" : "")")
        let composition = fromComposition
        let roots = settings.archiveRoots
        Task.detached(priority: .userInitiated) {
            let r = Result {
                try s.write(units: chosen, to: a.tape, drive: drive, generation: gen, formatIfBlank: a.isNew, options: opts,
                            allowedSourceRoots: roots) { e in
                    DispatchQueue.main.async {
                        switch e {
                        case .status(let t): self.say(t)
                        case .unit(let u, .progress(let p)):
                            self.progress = p
                            self.sessionProgress?.update(item: u, p)
                        case .unit(let u, .fileFailed(_, let f)): self.say("\(u): \(f)", .error)
                        case .unit(let u, .warning(let w)): self.say("\(u): \(w)", .warning)
                        default: break
                        }
                    }
                }
            }
            await MainActor.run { self.finished(r, assignment: a, composition: composition) }
        }
    }

    private func finished(_ r: Result<TapeSession.Result, Error>, assignment a: TapePlanner.Assignment, composition: CockpitBridge.Composition?) {
        session = nil
        busy = nil
        progress = nil
        sessionTicker?.invalidate()
        sessionTicker = nil
        sessionProgress?.tick()
        if let s = sessionProgress, !s.history.isEmpty { lastSession = s }
        sessionProgress = nil
        switch r {
        case .failure(let e):
            say("\(a.tape): \(e)", .error)
            reloadTapes()   // units sealed before the session stopped are in the catalogue
            export()        // and Cockpit reads them from the export
            Notifier.post(title: "Tape session stopped", body: "\(e)", failure: true, settings: app.settings.notifications)
        case .success(let res):
            for (u, why) in res.failedUnits { say("\(u) not archived: \(why)", .error) }
            for w in res.warnings { say(w, .warning) }
            if let why = res.stopped { say("Session stopped: \(why)", .error) }
            say(res.isComplete ? "\(a.tape) sealed: \(res.sealedUnits.joined(separator: ", "))" : "\(a.tape): \(res.sealedUnits.count) of \(a.units.count) archived",
                res.isComplete ? .info : .error)
            units.removeAll { res.sealedUnits.contains($0.name) }
            reloadTapes()
            export()
            writeLabel(a.tape)
            loadedTape = a.tape
            loadedTapeFree = nil   // read again with the drive; the catalogue knows the whole tape now
            Notifier.post(title: res.isComplete ? "\(a.tape) written and verified" : "\(a.tape) needs attention",
                          body: "\(res.sealedUnits.count) of \(a.units.count) items archived.", failure: !res.isComplete, settings: app.settings.notifications)
            if let c = composition, units.isEmpty, let bridge = cockpit {
                let report = CockpitBridge.Archived(tapes: [.init(tape: a.tape, items: res.sealedUnits)], failed: res.failedUnits.map(\.unit))
                Task { do { try await bridge.reportArchived(c.id, report); say("Cockpit told: composition \(c.id) archived") }
                       catch { say("Could not report to Cockpit: \(error)", .warning) } }
                fromComposition = nil
            }
        }
    }

    func stop() { session?.cancel() }

    func writeLabel(_ tape: String) {
        guard let catalog, let t = try? catalog.tape(tape) else { return }
        let folders = (try? catalog.topFolders(onTape: tape)) ?? []
        let url = app.reportsFolder.appendingPathComponent("Tapes").appendingPathComponent("\(TapeName.safeFileName(tape)).pdf")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try TapeLabelPDF.render(.init(tape: tape, generation: t.generation, written: Date(), units: folders.map { ($0.name, $0.bytes) },
                                          fileCount: t.fileCount, location: t.location), to: url)
            lastLabel = url
            say("Label: \(url.lastPathComponent)")
        } catch { say("Could not write the label: \(error)", .warning) }
    }

    // MARK: Restore

    func restoreSelected(to destination: URL) {
        guard let catalog = catalogueFor("Restore") else { return }
        let rows = results.filter { selected.contains("\($0.tape)\u{1}\($0.path)") }
        let byTape = Dictionary(grouping: rows, by: \.tape)
        guard byTape.count == 1, let (tape, files) = byTape.first else {
            say(byTape.isEmpty ? "Select files to restore." : "Select files from one tape at a time (\(byTape.keys.sorted().joined(separator: ", "))).", .warning)
            return
        }
        guard loadedTape == tape else { say("Insert \(tape), then press Restore again.", .warning); return }
        let d = driver, drive = settings.drive
        busy = "Restoring from \(tape)"
        Task.detached(priority: .userInitiated) {
            let r = Result { try TapeRestore.restore(paths: files.map(\.path), tape: tape, drive: drive, driver: d, catalog: catalog, destination: destination) }
            await MainActor.run {
                self.busy = nil
                switch r {
                case .success(let res):
                    if res.isVerified { self.say("Restored \(res.copy.fileCount) files from \(tape) to \(destination.path), verified against the catalogue") }
                    else {
                        self.say("Restore from \(tape) is NOT verified", .error)
                        for m in res.catalogMismatches.prefix(10) { self.say("✗ \(m) differs from what was archived", .error) }
                    }
                    for w in res.warnings { self.say(w, .warning) }
                case .failure(let e): self.say("Restore failed: \(e)", .error)
                }
            }
        }
    }

    // MARK: Cockpit

    /// The bridge, when a Cockpit address is set and acceptable: https, or http to this Mac only.
    var cockpit: CockpitBridge? {
        guard let u = SecureURL.acceptable(settings.cockpitURL) else { return nil }
        return CockpitBridge(baseURL: u, token: Keychain.get("cockpit-token"))
    }

    /// Why the Cockpit address is not used (shown under the field).
    var cockpitProblem: String? { SecureURL.problem(settings.cockpitURL) }

    func fetchCompositions() {
        guard let c = cockpit else { return }
        Task {
            do { compositions = try await c.compositions(); say("Cockpit: \(compositions.count) composition\(compositions.count == 1 ? "" : "s") ready") }
            catch { say("Cockpit: \(error)", .warning) }
        }
    }
}
