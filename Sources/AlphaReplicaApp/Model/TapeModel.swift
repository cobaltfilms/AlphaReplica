import Foundation
import SwiftUI
import AppKit
import ReplicaEngine
import ReplicaKit
import ReplicaTape
import ReplicaCockpit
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

    /// What searches use beside the catalogue: its search index (`TapeSearchIndex`, nil when it
    /// cannot be opened: searches then read the catalogue), and a connection of its own to the
    /// catalogue for the tapes the index does not have yet, so a long search neither holds the
    /// connection the pane uses nor outlives the next keystroke (`interrupt`).
    struct SearchStore {
        var url: URL
        var index: TapeSearchIndex?
        var catalog: TapeCatalog?
        nonisolated static func open(beside url: URL) -> SearchStore {
            SearchStore(url: url, index: try? TapeSearchIndex(url: TapeSearchIndex.url(beside: url)), catalog: try? TapeCatalog(url: url))
        }
    }
    private var openedSearch: SearchStore?
    private var searchStore: SearchStore? { openedSearch?.url == catalogURL ? openedSearch : nil }
    /// Each tape's revision when the tapes were last read (`reloadTapes`): which the index has.
    private(set) var revisions: [String: TapeCatalog.Revision] = [:]
    /// The search index being brought up to date: tapes read, tapes to read. Nil when it is.
    @Published var indexing: (done: Int, total: Int)?
    var indexStop: StopFlag?
    var indexAgain = false
    /// Searches as typed: only the last one runs to the end.
    private let searchTicket = SearchTicket()
    /// The last search needed a longer name: across every tape of a big catalogue, a name of one or
    /// two characters is not searched (it would read every path).
    @Published var searchTooShort = false

    final class SearchTicket: @unchecked Sendable {
        private let lock = NSLock(); private var current = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; current += 1; return current }
        func isCurrent(_ n: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return n == current }
    }
    /// What the catalogue is doing, shown in the TAPE pane: opening, or updating its paths.
    @Published var catalogueStatus: String?
    /// Why the catalogue could not be opened, or its paths could not be updated: shown in the TAPE
    /// pane (and logged) until it works.
    @Published var catalogueProblem: String?
    @Published var tapes: [TapeCatalog.Tape] = []
    // Find & restore (Paul, 2026-12-08): the tapes, then the folders of the one opened; a search
    // shows a matching folder once, never every file inside it loose.
    @Published var query = ""
    /// The catalogue rows the last search found (at most `searchLimit`).
    @Published var results: [TapeCatalog.FileRow] = []
    @Published var searchHits = TapeSearch.Hits()
    /// Tapes with more matching files than the search reads: only their first are shown.
    @Published var searchCut: [String] = []
    /// A search is under way (as the operator types).
    @Published var searching = false
    /// Bumped when a tape is opened, so Find & restore comes to the front.
    @Published var restoreTabRequest = 0
    /// What is ticked, on any number of tapes.
    @Published var restoreSelection = RestoreSelection()
    /// The size and file count of each ticked item (and of folders a search found).
    @Published var itemTotals: [RestoreSelection.Item: TotalPair] = [:]
    /// The tape opened in Find & restore (nil: the list of tapes), and the folder shown.
    @Published var browseTape: String?
    @Published var browsePath = ""
    /// Each tape opened, its folders (dropped when the catalogue says the tape changed).
    @Published var trees: [String: TapeTree] = [:]
    nonisolated static let searchLimit = 20_000
    nonisolated static let perTapeLimit = 5_000
    /// The items to archive. An item of a composition leaving the list (removed by hand, or the list
    /// replaced) may make that composition's report due.
    @Published var units: [TapeSession.Unit] = [] {
        didSet {
            let removed = Set(oldValue.map(Self.unitKey)).subtracting(units.map(Self.unitKey))
            guard !removed.isEmpty else { return }
            for t in ledger.tracks where !t.reported && !t.ids.isDisjoint(with: removed) { reportCompositionIfDone(t.composition.id) }
        }
    }
    @Published var compositions: [CockpitBridge.Composition] = []
    /// The composition the list was planned from (cleared once it is reported to Cockpit).
    @Published var fromComposition: CockpitBridge.Composition?
    /// Per composition used: its items, what each of its finished jobs archived, its report until
    /// Cockpit accepted it (version 1, docs/bridge.md § 12). Kept beside the catalogue, so a restart
    /// neither forgets a report nor calls earlier-archived items failed.
    let ledger: CompositionLedger
    /// The last problem with the record of ejected tapes said in the log (said once).
    private var ejectedRecordSaid: String?
    /// Sends the reports Cockpit has not accepted yet, while there are any.
    private var reportTimer: Timer?
    private var sending: Set<String> = []
    /// An item's identity in a composition: where it is read from and where it lands on the tape.
    static func unitKey(_ u: TapeSession.Unit) -> String { u.source.standardizedFileURL.path + "\u{1}" + u.pathOnTape }
    /// Names of tapes the catalogue records as erased (under another name): never proposed again.
    private var erasedNames: [String] = []
    @Published var preflight: [PreflightCheck] = []
    /// The drives LTFS listed the last time it could (it lists none while a drive is held: the list is
    /// kept, and a held drive another program uses is added from the process list).
    @Published var drives: [TapeDrive] = []
    /// Why the drives were not listed at the last check that asked for the list (a tape tool runs,
    /// a drive is in use, a firmware update runs: LTFS opens every drive to list them). Shown under
    /// the cards; nil once they are listed.
    @Published var drivesNotListed: String?
    /// A tape tool that may open any drive (ITDT…: `LTFSDriver.tapeTools`), seen at the last check;
    /// watched from the process list (nothing opened) until it is gone.
    @Published var tapeToolRunning: String?
    private var tapeToolWatch: Timer?
    /// What each drive holds and what this AlphaReplica does with it (the DRIVES cards).
    @Published var driveStates: [String: DriveInfo] = [:]
    /// Which drive takes which tape, who uses each one, when to look again (docs/bridge.md § 10).
    let scheduler = TapeDriveScheduler(drives: [])
    /// The sessions: running, waiting for a tape, and finished (until cleared).
    @Published var jobs: [TapeJob] = []
    @Published var log: [TransferJob.LogLine] = []
    /// A long task that is not a drive's (a Canister or Cockpit catalogue import).
    @Published var importing: String?
    /// Stops the Cockpit catalogue import between two pages; set while it runs.
    @Published private(set) var cockpitImportStop: StopFlag?
    /// When Cockpit's catalogue was last imported in this run (Settings, FIND & RESTORE).
    @Published var lastCockpitImport: Date?
    // Cockpit consulted live (docs/bridge.md § 1c; Paul, 2026-12-16: "c'est Cockpit la référence").
    /// Cockpit's LTO tapes, searched and browsed in Cockpit itself. Empty: no Cockpit, or one that
    /// only gives its catalogue to import (§ 1b). A tape this Mac's catalogue records under the same
    /// name (AlphaReplica wrote or read it) is left out: its own record is searched.
    @Published var cockpitTapes: [TapeCatalog.Tape] = []
    /// Cockpit answers the live calls.
    @Published var cockpitLive = false
    /// Why Cockpit's tapes could not be listed just now (FIND & RESTORE).
    @Published var cockpitLiveProblem: String?
    /// Folders of Cockpit's tapes listed so far: tape → folder path → what it holds.
    @Published var liveFolders: [String: [String: CockpitLive.Listing]] = [:]
    /// A folder Cockpit could not list: tape + "\u{1}" + path → why.
    @Published var liveFolderProblems: [String: String] = [:]
    /// The last search in Cockpit: it had more matches than it gave / why it failed.
    @Published var cockpitSearchMore = false
    @Published var cockpitSearchProblem: String?
    /// The copy of Cockpit's catalogue (imported before 0.6) leaving this Mac's catalogue.
    @Published var removingCockpitCopy: (done: Int, total: Int)?
    var liveFoldersAsked: Set<String> = []
    var cockpitLiveChecked: Date?
    var cockpitLiveChecking = false
    var cockpitLiveGeneration = 0
    var cockpitFingerprints: [String: String] = [:]
    /// Cockpit's LTO volumes at the last list (`cockpitTapes` are those not this Mac's own).
    var cockpitVolumes: [CockpitCatalogue.Volume] = []
    /// Restores whose files are being asked from Cockpit.
    @Published var liveRestoresPreparing = 0
    /// The self-test's stand-in for Cockpit.
    var liveSourceOverride: CockpitLive.Source?
    /// Tapes being read into the catalogue (Read its contents), by drive, and what each read is at.
    private var readers: [String: ReaderBox] = [:]
    @Published var readStatus: [String: String] = [:]
    @Published var lastLabel: URL?
    /// When the export was last written (the status bar).
    @Published var lastExport: Date?
    /// Samples running sessions every 2 s, so a drive that stands still shows as zero on the chart.
    private var sessionTicker: Timer?
    /// Looks at the drives while jobs wait for their tapes.
    private var waitTimer: Timer?

    // Maintenance: hardware and software around the drives.
    @Published var hardware: [TapeHardware] = []
    @Published var components: Components?
    @Published var latest: Components.Latest?
    let firmware = FirmwareCatalog.current()

    private(set) var driver: TapeDriver

    /// `openCatalogueNow`: opened before `init` returns (snapshots, whose catalogue is new and small);
    /// otherwise in the background.
    init(app: OffloadModel, catalogURL: URL = TapeCatalog.defaultURL, openCatalogueNow: Bool = false) {
        self.app = app
        self.realCatalogURL = catalogURL
        self.ledger = CompositionLedger(url: catalogURL.deletingLastPathComponent().appendingPathComponent("cockpit-compositions.json"))
        self.driver = Self.makeDriver(app.settings.tape)
        if let f = driver as? FolderTapeDriver { setDriveList((try? f.drives()) ?? []) }
        if openCatalogueNow {
            do { openedCatalog = try TapeCatalog(url: self.catalogURL) } catch { catalogueProblem = "\(error)" }
            if openedCatalog != nil { openedSearch = .open(beside: self.catalogURL) }
            reloadTapes()
        } else {
            openCatalogue()
        }
        if let p = ledger.problem { say(p, .warning) }
        ledger.onProblem = { [weak self] why in DispatchQueue.main.async { self?.say(why, .error) } }
        for p in ledger.refused { say("Composition \(p.id): refused by the planner: \(p.refused ?? ""). Not sent again on its own: Send again in TAPE › From Cockpit.", .error) }
        if !ledger.toSend.isEmpty { sendPendingReports() }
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
            let search: SearchStore? = (try? r.get()) == nil ? nil : .open(beside: url)
            await MainActor.run { self.catalogueOpened(r, url: url, merge: merge, search: search) }
        }
    }

    private func catalogueOpened(_ r: Result<TapeCatalog, Error>, url: URL, merge: Bool, search: SearchStore?) {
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
            openedSearch = search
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
        s.driver == "simulated" ? FolderTapeDriver(library: URL(fileURLWithPath: s.simulatedLibrary, isDirectory: true), driveCount: max(1, min(s.simulatedDrives, 8)))
                                : LTFSDriver()
    }

    var settings: TapeSettings { app.settings.tape }
    var isSimulated: Bool { driver is FolderTapeDriver }
    var pad: Int? { settings.padDigits > 0 ? settings.padDigits : nil }

    func driverChanged() {
        guard !jobs.contains(where: { $0.phase.isActive }), !driveStates.values.contains(where: { $0.mount != nil || $0.activity != nil }) else {
            say("The tape drives are in use: the change applies once they are idle (quit and reopen AlphaReplica).", .warning)
            return
        }
        indexStop?.set(); indexStop = nil; indexing = nil
        driver = Self.makeDriver(settings)
        drives = []
        driveStates = [:]
        scheduler.setDrives([])
        reloadTapes()   // the other catalogue (real or simulated)
        openCatalogue()
        checkAllDrives()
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

    func reloadTapes() {
        tapes = (try? catalog?.tapes()) ?? []
        applyCockpitVolumes()
        revisions = (try? catalog?.revisions()) ?? [:]
        // A tape written, erased or imported since it was opened is read again when opened next.
        for (name, tree) in trees {
            let now = tapes.first { $0.name == name }
            if now?.fileCount != tree.folder("")?.files || now?.used != tree.folder("")?.bytes { trees[name] = nil }
        }
        // A tape gone from the catalogue (erased under another name, another catalogue): closed, unticked.
        let local = Set(tapes.map(\.name)), names = local.union(cockpitTapes.map(\.name))
        if let t = browseTape { if isLive(t) { } else if local.contains(t) { loadTree(t) } else { closeTape() } }
        for t in restoreSelection.tapes where !names.contains(t) { restoreSelection.removeAll(onTape: t) }
        for i in restoreSelection.items { itemTotals[i] = totals(of: i) }
        erasedNames = ((try? catalog?.erasedTapes()) ?? []).map(\.name)
        refreshSearchIndex()
        refreshCockpitLive()
        removeCockpitCopy()
    }

    /// Brings the search index up to date in the background: each tape new or changed since it was
    /// read is read again (a few seconds for a million files), a tape gone is dropped. One run at a
    /// time; a change meanwhile runs it again after. Searches go on meanwhile: a tape not read yet
    /// is searched in the catalogue (slower).
    func refreshSearchIndex() {
        guard let store = searchStore, let indexURL = store.index?.url else { return }
        if indexStop != nil { indexAgain = true; return }
        let stop = StopFlag()
        indexStop = stop
        let url = store.url
        // Once Cockpit answers live, the copy of its catalogue is not indexed (it is leaving).
        let leaving = cockpitLive ? Set(tapes.filter { $0.origin == "cockpit" }.map(\.name)) : []
        Task.detached(priority: .utility) {
            var problem: String?
            do {
                let cat = try TapeCatalog(url: url)
                let ix = try TapeSearchIndex(url: indexURL)
                let work = try ix.work(against: try cat.revisions().filter { !leaving.contains($0.key) })
                for t in work.drop { try ix.drop(t) }
                let total = work.build.count
                if total > 0 { await MainActor.run { if self.indexStop === stop { self.indexing = (0, total) } } }
                for (i, t) in work.build.enumerated() {
                    if stop.isSet { break }
                    try ix.build(t, from: cat, shouldStop: { stop.isSet })
                    await MainActor.run { if self.indexStop === stop { self.indexing = (i + 1, total) } }
                }
            } catch is TapeSearchIndex.Stopped {
            } catch { problem = "\(error)" }
            let failed = problem
            await MainActor.run {
                guard self.indexStop === stop else { return }
                self.indexStop = nil
                self.indexing = nil
                if let failed { self.say("The search index could not be brought up to date (\(failed)): searches read the catalogue instead, slower.", .warning) }
                if self.indexAgain {
                    self.indexAgain = false
                    if failed == nil { self.refreshSearchIndex() }
                }
            }
        }
    }

    /// Searches at once, on the main thread (the self-test, snapshots). Within the open tape, else every tape.
    func search() {
        _ = searchTicket.next()
        stopSearches()
        guard let c = catalog else { return }
        let found = Self.runSearch(searchStore?.catalog ?? c, index: searchStore?.index, revisions: revisions,
                                   query: query, tape: browseTape, tapes: tapes.map(\.name))
        searching = false
        showSearch(found, query: query)
    }

    /// Searches in the background (as the operator types, after `delay`; Return: at once). The search
    /// under way is stopped: an older search never replaces a newer one, nor makes it wait.
    func searchSoon(delay: Double = 0.2) {
        let ticket = searchTicket.next()
        stopSearches()
        let q = query, tape = browseTape, names = findTapes.map(\.name), revs = revisions, store = searchStore
        guard let c = catalog, !q.trimmingCharacters(in: .whitespaces).isEmpty else { searching = false; showSearch(.init(), query: q); return }
        searching = true
        let current = searchTicket
        // Cockpit's tapes are searched in Cockpit (docs/bridge.md § 1c), at the same time.
        let live = liveSearchPlan(tape: tape)
        Task.detached(priority: .userInitiated) {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            guard current.isCurrent(ticket) else { return }
            async let inCockpit = Self.searchCockpit(live, query: q, tape: tape)
            var found = live?.onlyCockpit == true ? Found()
                : Self.runSearch(store?.catalog ?? c, index: store?.index, revisions: revs, query: q, tape: tape, tapes: names,
                                 isCancelled: { !current.isCurrent(ticket) })
            let fromCockpit = await inCockpit
            guard current.isCurrent(ticket) else { return }
            Self.merge(fromCockpit, into: &found)
            let result = found
            await MainActor.run { if current.isCurrent(ticket) { self.searching = false; self.showSearch(result, query: q) } }
        }
    }

    /// Stops the statement a search runs now (it is no longer wanted).
    private func stopSearches() {
        searchStore?.index?.interrupt()
        searchStore?.catalog?.interrupt()
    }

    struct Found: Sendable {
        var rows: [TapeCatalog.FileRow] = []
        var hits = TapeSearch.Hits()
        /// Tapes with more matching files than read: only their first are grouped.
        var cut: [String] = []
        var totals: [RestoreSelection.Item: TotalPair] = [:]
        var tooShort = false
        /// Cockpit had more matches than it gave; why Cockpit was not searched.
        var cockpitMore = false
        var cockpitProblem: String?
    }
    typealias TotalPair = (bytes: UInt64, files: Int)

    /// Tape by tape (Fable's review, 2026-12-08: one limit over all tapes hid every tape after a big
    /// one), grouped into folders, with each folder's size: off the main thread when it can be.
    /// Through the search index for the tapes it has at `revisions` (Paul, 2026-12-16: 19 million
    /// files, 17 s a search without it), else in the catalogue. `isCancelled`: a newer search came.
    nonisolated static func runSearch(_ c: TapeCatalog, index: TapeSearchIndex?, revisions: [String: TapeCatalog.Revision],
                                      query q: String, tape: String?, tapes: [String], isCancelled: () -> Bool = { false }) -> Found {
        var f = Found()
        let names = tape.map { [$0] } ?? tapes
        // One or two characters cannot use the index: across every tape of a big catalogue they would
        // read every path, so the third is waited for (tapes whose name matches are still shown).
        if tape == nil, q.trimmingCharacters(in: .whitespaces).count < 3,
           names.reduce(0, { $0 + (revisions[$1]?.files ?? 0) }) > shortQueryFiles {
            f.tooShort = true
            return f
        }
        let r = CatalogueSearch.run(q, tapes: names, revisions: revisions, catalog: c, index: index,
                                    limit: tape == nil ? perTapeLimit : searchLimit, isCancelled: isCancelled)
        f.rows = r.rows
        f.cut = r.cut
        if r.cancelled { return f }
        f.hits = TapeSearch.group(f.rows, query: q)
        for h in f.hits.folders.prefix(500) {
            if isCancelled() { return f }
            f.totals[.init(tape: h.tape, path: h.path, isFolder: true)] = folderTotals(h.tape, h.path, catalog: c, index: index, revisions: revisions)
        }
        return f
    }

    /// Above this many files, a name of one or two characters is not searched across every tape.
    nonisolated static let shortQueryFiles = 1_000_000

    /// A folder's size and file count: from the index when it has the tape as it is now (a lookup),
    /// else counted in the catalogue (every file of the folder read).
    nonisolated static func folderTotals(_ tape: String, _ path: String, catalog: TapeCatalog?, index: TapeSearchIndex?,
                                         revisions: [String: TapeCatalog.Revision]) -> TotalPair {
        if let index, let rev = revisions[tape], let t = try? index.totals(tape: tape, path: path, revision: rev) { return t }
        return (try? catalog?.totals(onTape: tape, under: path)) ?? (0, 0)
    }

    private func showSearch(_ found: Found, query q: String) {
        results = found.rows
        searchCut = found.cut
        searchHits = found.hits
        searchTooShort = found.tooShort
        cockpitSearchMore = found.cockpitMore
        cockpitSearchProblem = found.cockpitProblem
        for (k, v) in found.totals { itemTotals[k] = v }
        fillLiveFolderTotals(found.hits.folders)
    }

    /// Tapes whose name holds the search (a tape named in the field, "ARCLTO8_115/" too).
    var tapesMatchingQuery: [TapeCatalog.Tape] {
        let q = TapeTree.clean(query.trimmingCharacters(in: .whitespaces))
        guard !q.isEmpty, browseTape == nil else { return [] }
        return (findTapes + cockpitTapes).filter { $0.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Opens `tape` at `path` in Find & restore; its folders are read from the catalogue once.
    func openTape(_ tape: String, at path: String = "") {
        browseTape = tape
        browsePath = TapeTree.clean(path)
        restoreTabRequest += 1
        if !query.isEmpty { query = ""; showSearch(.init(), query: "") }
        if isLive(tape) { loadLiveFolder(tape, browsePath) } else { loadTree(tape) }
    }

    private func loadTree(_ tape: String) {
        guard trees[tape] == nil, !isLive(tape), let c = catalog else { return }
        Task.detached(priority: .userInitiated) {
            do {
                let tree = TapeTree(tape: tape, rows: try c.files(onTape: tape))
                await MainActor.run { self.trees[tape] = tree }
            } catch {
                await MainActor.run {
                    self.say("\(tape): its folders cannot be read from the catalogue (\(error)).", .error)
                    if self.browseTape == tape { self.closeTape() }
                }
            }
        }
    }

    func closeTape() { browseTape = nil; browsePath = ""; if !query.isEmpty { query = ""; showSearch(.init(), query: "") } }

    /// The size and file count of an item: from the tape's folders when opened, else the catalogue.
    func totals(of item: RestoreSelection.Item) -> TotalPair {
        if isLive(item.tape) { return liveTotals(item) ?? itemTotals[item] ?? (0, 0) }
        if let t = trees[item.tape] {
            if item.isFolder, let f = t.folder(item.path) { return (f.bytes, f.files) }
            if !item.isFolder, let f = t.file(item.path) { return (f.size, 1) }
        }
        if item.isFolder { return Self.folderTotals(item.tape, item.path, catalog: catalog, index: searchStore?.index, revisions: revisions) }
        return (try? catalog?.totals(onTape: item.tape, under: item.path)) ?? (0, 0)
    }

    func toggle(_ item: RestoreSelection.Item) {
        restoreSelection.toggle(tape: item.tape, path: item.path, isFolder: item.isFolder)
        if restoreSelection.items.contains(item), itemTotals[item] == nil { itemTotals[item] = totals(of: item) }
        // Its files are read now, in the background, rather than when Restore is clicked (on the
        // main thread, seconds for a tape of a million files).
        if restoreSelection.items.contains(item) { loadTree(item.tape) }
    }

    /// What is ticked: files, size, tapes.
    var selectionSummary: (files: Int, bytes: UInt64, folders: Int, tapes: [String]) {
        var files = 0, bytes: UInt64 = 0
        for i in restoreSelection.items { let t = itemTotals[i] ?? totals(of: i); files += t.files; bytes += t.bytes }
        return (files, bytes, restoreSelection.items.filter(\.isFolder).count, restoreSelection.tapes)
    }

    /// Where a tape is now: in a drive (mounted or not), ejected in a drive's mouth, or its shelf.
    func whereIs(_ tape: String) -> (text: String, inDrive: Bool)? {
        for d in driveStates.keys.sorted() {
            guard let s = driveStates[d] else { continue }
            if s.tape == tape {
                if case .readOnly? = s.mount { return ("Drive \(d) · mounted", true) }
                return ("Drive \(d)", true)
            }
            if case .ejected(tape?) = s.holds { return ("Ejected · drive \(d)", true) }
        }
        let loc = tapes.first { $0.name == tape }?.location ?? ""
        return loc.isEmpty ? nil : (loc, false)
    }

    func importCanister(_ folder: URL) {
        guard let catalog = catalogueFor("Canister import") else { return }
        importing = "Importing Canister catalogues…"
        let pad = self.pad
        Task.detached(priority: .userInitiated) {
            let r = Result { try CanisterImport.run(canisterFolder: folder, into: catalog, padDigits: pad) }
            await MainActor.run {
                self.importing = nil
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

    /// Cockpit's catalogue of LTO tapes (docs/bridge.md § 1b): a tape AlphaReplica never wrote then
    /// shows in FIND & RESTORE with Cockpit's hashes. Only tapes whose catalogue changed are read.
    func importCockpitCatalogue() {
        guard importing == nil else { return }
        guard let bridge = cockpit else { say("Cockpit catalogue: set Cockpit's address and token first (Settings › Tape › Cockpit).", .warning); return }
        guard let catalog = catalogueFor("Cockpit catalogue import") else { return }
        let planner = CockpitCatalogue.HTTP(baseURL: bridge.baseURL, token: bridge.token)
        let stop = StopFlag()
        cockpitImportStop = stop
        importing = "Importing Cockpit's catalogue…"
        say("Cockpit catalogue: importing")
        Task.detached(priority: .userInitiated) {
            let r: Result<CockpitCatalogueImport.Summary, Error>
            do {
                r = .success(try await CockpitCatalogueImport.run(from: planner, into: catalog, isCancelled: { stop.isSet }, progress: { line in
                    Task { @MainActor in if self.importing != nil { self.importing = "Cockpit catalogue · \(line)" } }
                }))
            } catch { r = .failure(error) }
            await MainActor.run {
                self.importing = nil
                self.cockpitImportStop = nil
                switch r {
                case .success(let s):
                    self.say("Cockpit catalogue: \(s.imported.count) tape\(s.imported.count == 1 ? "" : "s") imported (\(s.files) files), \(s.unchanged) unchanged" +
                             (s.removed.isEmpty ? "" : ", \(s.removed.count) removed (no longer in Cockpit: \(s.removed.joined(separator: ", ")))") +
                             (s.disks > 0 ? "; \(s.disks) disk\(s.disks == 1 ? "" : "s") not imported (tapes only for now)" : ""))
                    for k in s.skipped { self.say("Cockpit catalogue: \(k.tape) skipped, \(k.why)", .warning) }
                    for f in s.failed { self.say("Cockpit catalogue: \(f.tape) not imported, \(f.why)", .error) }
                    self.lastCockpitImport = Date()
                case .failure(is CancellationError): self.say("Cockpit catalogue: stopped; the tapes read so far are imported", .warning)
                case .failure(let e): self.say("Cockpit catalogue import failed: \(e)", .error)
                }
                self.reloadTapes()
            }
        }
    }

    func stopCockpitImport() { cockpitImportStop?.set() }

    final class StopFlag: @unchecked Sendable {
        private let lock = NSLock(); private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    func export() {
        guard let catalog = catalogueFor("Export") else { return }
        let folder = exportFolder
        Task.detached(priority: .utility) {
            let ok = (try? CatalogExport.exportAll(catalog: catalog, to: folder)) != nil
            if ok { await MainActor.run { self.lastExport = Date() } }
        }
    }

    // MARK: Drives

    /// The drives in order (0, 1, …).
    var orderedDrives: [DriveInfo] {
        driveStates.values.sorted { (Int($0.id) ?? Int.max, $0.id) < (Int($1.id) ?? Int.max, $1.id) }
    }
    /// The drive TAPE's *One drive* mode works with, proposed first otherwise (Settings keeps it).
    var selectedDrive: DriveInfo? { driveStates[settings.drive] }

    // The selected drive, in the words the single-drive pane used (the self-test reads them).
    var loadedTape: String? { selectedDrive?.tape }
    var loadedTapeFree: UInt64? { selectedDrive?.info?.usableFree }
    var tapeInDrive: Bool { selectedDrive.map { $0.holds == .blank || $0.tape != nil } ?? false }
    var driveStatus: String {
        guard let d = selectedDrive else { return "Not checked" }
        if d.activity == .checking { return "Checking…" }
        if let h = d.heldBy { return "Drive \(d.id) is in use by \(h.description)" }
        switch d.holds {
        case .tape(let t): return "\(t) in drive \(d.id)"
        case .blank: return "Blank or not LTFS in drive \(d.id): formatting destroys it"
        case .empty: return "No tape in drive \(d.id)"
        case .ejected(let t): return "\(t ?? "A tape") ejected from drive \(d.id) (still in its mouth: take it out, or Reload it)"
        case .unknown: return d.problem ?? "Not checked"
        }
    }

    /// What keeps the drives (or the catalogue) busy now, in words; nil when nothing runs. A job
    /// waiting for its tape is not busy (`waitingJobs`).
    var busy: String? {
        if let i = importing { return i }
        if let j = jobs.first(where: { $0.phase.isActive && !$0.phase.isWaiting }) { return "\(j.title): \(Self.phaseWords(j.phase))" }
        if let d = orderedDrives.first(where: { $0.activity != nil && $0.activity != .checking }) {
            return "drive \(d.id): \(DriveCard(cardInput(d)).state.lowercased())"
        }
        if let d = orderedDrives.first(where: { $0.mount != nil }) { return "drive \(d.id): \(d.tape ?? "a tape") is mounted" }
        return nil
    }
    var waitingJobs: [TapeJob] { jobs.filter { $0.phase.isWaiting } }
    /// Nothing runs, nothing is looked at: the self-test waits for this.
    var isIdle: Bool { busy == nil && !driveStates.values.contains { $0.activity != nil } }

    static func phaseWords(_ p: TapeJob.Phase) -> String {
        switch p {
        case .waiting(let w): return w
        case .preparing: return "preparing"
        case .writing: return "writing"
        case .indexing: return "writing the LTFS index"
        case .readingBack: return "reading back"
        case .unmounting: return "unmounting (LTFS writes its index)"
        case .restoring: return "restoring"
        case .ejecting: return "ejecting"
        case .sealed: return "sealed"
        case .partial(let w): return w
        case .failed(let w): return w
        case .stopped: return "stopped"
        }
    }

    /// The list of drives (LTFS's, or the simulated library's): what is known of each stays.
    func setDriveList(_ list: [TapeDrive]) {
        drives = list.sorted { (Int($0.id) ?? Int.max, $0.id) < (Int($1.id) ?? Int.max, $1.id) }
        for d in list {
            var s = driveStates[d.id] ?? DriveInfo(id: d.id)
            s.model = d.model; s.serial = d.serial
            driveStates[d.id] = s
        }
        for (id, s) in driveStates where !list.contains(where: { $0.id == id }) && s.isIdle && s.mount == nil {
            driveStates[id] = nil
        }
        scheduler.setDrives(orderedDrives.map(\.id))
    }

    /// What a drive's card is given: the drive, and a job waiting for its tape there.
    func cardInput(_ d: DriveInfo) -> DriveCard.Input {
        var activity = d.activity
        if activity == nil, let j = waitingJobs.last(where: { $0.drives.contains(d.id) }), let i = j.drives.firstIndex(of: d.id) {
            let t = j.tapes[min(i, j.tapes.count - 1)]
            let needed = j.isNew.count > i && j.isNew[i] ? d.holds != .blank : (d.holds != .tape(t) && d.holds != .ejected(t))
            if needed { activity = .waitingForTape(j.isNew.count > i && j.isNew[i] ? "a blank tape (\(t))" : t) }
        }
        return DriveCard.Input(drive: d.id, holds: d.holds, heldBy: d.heldBy, mount: d.mount, activity: activity,
                               canEjectBlank: driver.canEjectBlank, problem: d.problem)
    }
    func card(_ d: DriveInfo) -> DriveCard { DriveCard(cardInput(d)) }

    /// Looks at the selected drive (the list of drives too).
    func refreshDrive() { checkDrives([settings.drive], list: true) }
    /// Check both drives (every drive): the list, who holds each, what each idle one holds.
    func checkAllDrives() { checkDrives(nil, list: true) }

    /// Who holds each drive (never opened then), then what each idle drive among `ids` (default:
    /// every one) holds — reading a tape's name is a read-only mount. A drive this AlphaReplica uses
    /// (a session, a mount, a look) is left alone.
    func checkDrives(_ ids: [String]?, list: Bool = false) {
        let d = driver, sim = isSimulated, firmware = firmwareRunning
        // In use by this AlphaReplica (an activity, a mount). A drive another program held at the last
        // look is not: who holds it is asked again (without opening it), and it is read once let go.
        let inUse = Set(driveStates.values.filter { $0.activity != nil || $0.mount != nil }.map(\.id))
        let known = Set(driveStates.keys).union(ids ?? [])
        let targets = (ids ?? orderedDrives.map(\.id)).filter { !inUse.contains($0) }
        let ejectedBefore = Set(targets.filter { if case .ejected? = driveStates[$0]?.holds { return true }; return false })
        for id in targets { driveStates[id, default: DriveInfo(id: id)].activity = .checking }
        Task.detached(priority: .userInitiated) {
            let checks = d.preflight()
            // LTFS lists drives by opening each one: never while any ltfs (Canister's, another
            // AlphaReplica's, this one's) holds one. The held drives are named from the process list.
            // Nor while a tape tool may open any drive, a drive's lock is held, or a firmware update
            // runs (`LTFSDriver.listingHeldBack`): said under the cards.
            let busy = sim ? [:] : LTFSDriver.busyDrives()
            let tool = sim ? nil : LTFSDriver.tapeTools().first.map { "\($0.owner) (pid \($0.pid))" }
            var listed: [TapeDrive]?
            var notListed: String?
            if list || sim {
                if firmware { notListed = "A firmware update runs: the drives are listed once it is over." }
                else { do { listed = try d.drives() } catch { notListed = "\(error)" } }
            }
            let asked = list || sim
            let all = known.union(listed?.map(\.id) ?? []).union(busy.keys)
            var holders: [String: DriveHolder] = [:]
            for id in all where !inUse.contains(id) {
                if let h = d.holder(of: id) { holders[id] = h }
                else if let b = busy[id] { holders[id] = DriveHolder(owner: b.owner, tape: b.tape, mountPoint: b.mountPoint, isAlphaReplica: b.owner == "AlphaReplica") }
            }
            var looked: [String: Result<TapeInfo?, Error>] = [:]
            // Never loads a cartridge in a drive's mouth: only Reload does (`TapeLook`).
            for id in targets where holders[id] == nil {
                looked[id] = Result { try TapeLook.info(driver: d, drive: id, mayLoad: false, knownEjected: ejectedBefore.contains(id)) }
            }
            let heldNow = holders, lookedNow = looked, recordProblem = d.ejectedRecordProblem
            let listedNow = listed, notListedNow = notListed
            await MainActor.run {
                self.preflight = checks
                if asked { self.drivesNotListed = notListedNow }
                self.sawTapeTool(tool)
                if let p = recordProblem, p != self.ejectedRecordSaid { self.ejectedRecordSaid = p; self.say(p, .warning) }
                var list = listedNow ?? self.drives
                for id in all.sorted() where !list.contains(where: { $0.id == id }) { list.append(TapeDrive(id: id, model: "", serial: "")) }
                self.setDriveList(list)
                for id in all where !inUse.contains(id) {
                    self.driveStates[id]?.heldBy = heldNow[id]
                    self.scheduler.heldByOther(id, heldNow[id])
                }
                for id in targets {
                    if self.driveStates[id]?.activity == .checking { self.driveStates[id]?.activity = nil }
                    guard let r = lookedNow[id] else { continue }
                    switch r {
                    case .success(let info):
                        let holds: TapeDriveScheduler.Holds = info.map { .tape($0.name) } ?? .blank
                        self.driveStates[id]?.holds = holds
                        self.driveStates[id]?.info = info
                        self.driveStates[id]?.problem = nil
                        self.driveStates[id]?.seen = Date()
                        self.scheduler.saw(id, holds: holds)
                        if info?.unmountedLeftover == true { self.say("Drive \(id): unmounted a tape an earlier AlphaReplica left mounted.", .warning) }
                    case .failure(let e as TapeError) where e.isNoTape:
                        self.driveStates[id]?.holds = .empty
                        self.driveStates[id]?.info = nil
                        self.driveStates[id]?.problem = nil
                        self.driveStates[id]?.seen = Date()
                        self.scheduler.saw(id, holds: .empty)
                    case .failure(let e as TapeError) where e.isInMouth:
                        let holds = TapeDriveScheduler.Holds.ejected(d.ejectedTape(in: id)?.tape)
                        self.driveStates[id]?.holds = holds
                        self.driveStates[id]?.info = nil
                        self.driveStates[id]?.problem = nil
                        self.driveStates[id]?.seen = Date()
                        self.scheduler.saw(id, holds: holds)
                    case .failure(let e):
                        self.driveStates[id]?.holds = .unknown
                        self.driveStates[id]?.info = nil
                        self.driveStates[id]?.problem = "\(e)"
                        self.scheduler.lookFailed(id, "\(e)")
                    }
                }
                self.tryStartWaiting()
            }
        }
    }

    /// A firmware update holds every drive (`beginFirmwareUpdate`).
    var firmwareRunning: Bool { driveStates.values.contains { $0.activity == .firmware } }

    /// Why « Check the drives » cannot be pressed now (nil: it can).
    var checkBlocked: String? {
        if firmwareRunning { return "A firmware update runs: the drives are left alone until it is over" }
        if let t = tapeToolRunning { return "\(t) runs and may open any drive: the drives are left alone until it quits" }
        return nil
    }

    /// The tape tool seen now (nil: none). While one runs, the process list is read again every
    /// 5 s (nothing opened), so Check comes back once it quits.
    private func sawTapeTool(_ tool: String?) {
        tapeToolRunning = tool
        if tool == nil { tapeToolWatch?.invalidate(); tapeToolWatch = nil; return }
        guard tapeToolWatch == nil, !isSimulated else { return }
        tapeToolWatch = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookForTapeTools() }
        }
    }

    private func lookForTapeTools() {
        Task.detached(priority: .utility) {
            let now = LTFSDriver.tapeTools().first.map { "\($0.owner) (pid \($0.pid))" }
            await MainActor.run { self.sawTapeTool(now) }
        }
    }

    /// Picks the drive *One drive* writes with (kept in the settings) and looks at it if unknown.
    func selectDrive(_ id: String) {
        guard id != settings.drive else { return }
        app.settings.tape.drive = id
        if driveStates[id]?.holds == .unknown, driveStates[id]?.isIdle == true { checkDrives([id]) }
    }

    /// Only for the simulated library: what the selected drive holds (nil: a blank tape).
    var simulatedLoad: String? {
        get { loadedTape }
        set { loadSimulated(newValue, in: settings.drive) }
    }

    /// Simulated library: puts `tape` (nil: a blank one) in an idle drive; it is looked at next.
    func loadSimulated(_ tape: String?, in id: String) {
        guard let f = driver as? FolderTapeDriver, driveStates[id]?.isIdle ?? true, driveStates[id]?.mount == nil else { return }
        f.load(tape, in: id)
        driveStates[id]?.holds = .unknown
        driveStates[id]?.info = nil
        scheduler.lookSoon(id)
    }

    /// Simulated library: the drive is emptied by hand.
    func emptySimulated(_ id: String) {
        guard let f = driver as? FolderTapeDriver, driveStates[id]?.isIdle ?? true, driveStates[id]?.mount == nil else { return }
        f.unload(id)
        driveStates[id]?.holds = .empty
        driveStates[id]?.info = nil
        scheduler.saw(id, holds: .empty)
        tryStartWaiting()
    }

    /// Simulated library: the operator pushes an ejected cartridge back in; it loads itself and is
    /// looked at next.
    func pushInSimulated(_ id: String) {
        guard let f = driver as? FolderTapeDriver, driveStates[id]?.isIdle ?? true, driveStates[id]?.mount == nil else { return }
        f.pushIn(id)
        driveStates[id]?.holds = .unknown
        driveStates[id]?.info = nil
        scheduler.lookSoon(id)
        checkDrives([id])
    }

    /// Mount: read-only, to browse the tape in the Finder. The drive is this AlphaReplica's until
    /// Unmount (a write session unmounts it first and mounts it for writing itself).
    func mountReadOnly(_ id: String) {
        guard let d = driveStates[id], card(d).mount.enabled, let tape = d.tape else { return }
        do { try scheduler.take(id, for: "mount") } catch { say("\(error)", .error); return }
        driveStates[id]?.activity = .mounting
        say("Drive \(id) · \(tape): mounting read-only")
        let drv = driver
        Task.detached(priority: .userInitiated) {
            let r = Result { () throws -> URL in
                let root = try drv.mount(drive: id, readOnly: true)
                // The tape is identified again: the drive may hold another one since the last look.
                do { try drv.verifyMount(drive: id, root: root, tape: tape, writable: false) }
                catch { try? drv.unmount(drive: id); throw error }
                return root
            }
            await MainActor.run {
                self.driveStates[id]?.activity = nil
                switch r {
                case .success(let root):
                    self.driveStates[id]?.mount = .readOnly(root)
                    self.say("Drive \(id) · \(tape) mounted read-only at \(root.path)")
                case .failure(let e):
                    self.scheduler.giveBack(id)
                    self.driveStates[id]?.holds = .unknown
                    self.say("Drive \(id): could not mount \(tape): \(e)", .error)
                }
            }
        }
    }

    /// Read its contents (TAPE › Drive): the tape's file list from its LTFS index and the hashes its
    /// own hash lists give (`hash`: every file read instead, hours), into the catalogue, so a tape
    /// AlphaReplica never wrote nor indexed can be restored (Paul, 2026-12-16). One read-only mount;
    /// a tape this AlphaReplica mounted to browse is read from that mount, which stays.
    func readContents(_ id: String, hash: Bool = false) {
        guard let d = driveStates[id], let tape = d.tape, d.activity == nil, readers[id] == nil else { return }
        guard let catalog = catalogueFor("Read \(tape)") else { return }
        let browseRoot: URL? = { if case .readOnly(let u)? = d.mount { return u }; return nil }()
        if browseRoot == nil {
            guard card(d).mount.enabled else { say("Drive \(id): \(card(d).mount.reason ?? "busy"); \(tape) is not read", .warning); return }
            do { try scheduler.take(id, for: "index") } catch { say("\(error)", .error); return }
        }
        driveStates[id]?.activity = .indexing
        readStatus[id] = hash ? "reading every file" : "reading its file list"
        say("Drive \(id) · \(tape): reading its contents\(hash ? " and every file (hours)" : "") into the catalogue (read-only)")
        let drv = driver
        let holder = ReaderBox()
        Task.detached(priority: .userInitiated) {
            let progress: (TapeIndexer.Progress) -> Void = { p in
                let text: String
                switch p.phase {
                case .indexing: text = p.currentFile?.hasPrefix("reading the hash lists") == true ? p.currentFile! : "\(p.filesDone.formatted()) files listed"
                case .hashing: text = "\(p.filesDone.formatted()) of \(p.filesTotal.formatted()) files read · \(ByteCount.format(p.bytesDone)) of \(ByteCount.format(p.bytesTotal))"
                }
                DispatchQueue.main.async { if self.readStatus[id] != nil { self.readStatus[id] = text } }
            }
            let r = Result { () throws -> TapeIndexer.Result in
                if let root = browseRoot {
                    try drv.verifyMount(drive: id, root: root, tape: tape, writable: false)
                    let i = TapeIndexer(root: root, tape: tape, verify: { try drv.verifyMount(drive: id, root: root, tape: tape, writable: false) })
                    holder.set(i)
                    return try i.run(hash: hash, catalog: catalog, progress: progress)
                }
                return try TapeIndexer.readTape(drive: id, tape: tape, driver: drv, catalog: catalog, hash: hash, indexer: { holder.set($0) }, progress: progress)
            }
            await MainActor.run {
                self.readers[id] = nil
                self.readStatus[id] = nil
                self.driveStates[id]?.activity = nil
                if browseRoot == nil { self.scheduler.giveBack(id, holds: .tape(tape)) }
                switch r {
                case .success(let x):
                    let hashes = hash ? "\(x.hashed) read for their hashes" : x.fromLists > 0 ? "\(x.fromLists) with a hash from the lists on the tape" : "no hash list on the tape"
                    self.say("\(tape): \(x.files.formatted()) files, \(ByteCount.format(x.bytes)) in the catalogue (\(hashes)). Tick what to restore in Find & restore.")
                    if x.withHash < x.files && !hash {
                        self.say("\(tape): \(x.files - x.withHash) files have no hash: restored, they are read back from the destination but not verified against the archive", .warning)
                    }
                    for u in x.unreadable.prefix(10) { self.say("\(tape): \(u.path) could not be read (\(u.why))", .warning) }
                    self.export()
                    self.openTape(tape)
                case .failure(is CancellationError):
                    self.say("\(tape): reading stopped; what was read is in the catalogue", .warning)
                    self.export()
                case .failure(let e):
                    self.say("Drive \(id) · \(tape): could not read its contents: \(e)", .error)
                    if browseRoot == nil { self.driveStates[id]?.holds = .unknown; self.scheduler.lookSoon(id) }
                }
                self.reloadTapes()
                self.tryStartWaiting()
            }
        }
        readers[id] = holder
    }

    /// Stops a read of a tape's contents (between two files).
    func stopReading(_ id: String) { readers[id]?.cancel() }

    final class ReaderBox: @unchecked Sendable {
        private let lock = NSLock(); private var indexer: TapeIndexer?; private var stopped = false
        func set(_ i: TapeIndexer) { lock.lock(); indexer = i; let s = stopped; lock.unlock(); if s { i.cancel() } }
        func cancel() { lock.lock(); stopped = true; let i = indexer; lock.unlock(); i?.cancel() }
    }

    func showInFinder(_ id: String) {
        if case .readOnly(let root)? = driveStates[id]?.mount { NSWorkspace.shared.open(root) }
    }

    /// Unmount a read-only mount of this AlphaReplica's. LTFS may write the tape's index on the way
    /// out: it can take minutes, shown as its own phase.
    func unmountDrive(_ id: String) {
        guard let d = driveStates[id], card(d).unmount.enabled else { return }
        driveStates[id]?.activity = .unmounting
        say("Drive \(id) · \(d.tape ?? "tape"): unmounting (LTFS writes the tape's index; it can take a few minutes)")
        let drv = driver, holds = d.holds
        Task.detached(priority: .userInitiated) {
            let r = Result { try drv.unmount(drive: id) }
            await MainActor.run {
                self.driveStates[id]?.activity = nil
                switch r {
                case .success:
                    self.driveStates[id]?.mount = nil
                    self.scheduler.giveBack(id, holds: holds)
                    self.say("Drive \(id) · \(d.tape ?? "tape") unmounted")
                    self.tryStartWaiting()
                case .failure(let e):
                    self.say("Drive \(id) could not be unmounted: \(e)", .error)
                }
            }
        }
    }

    /// Eject: only an unmounted tape in an idle drive (`DriveCard`, then the driver's own refusals).
    /// Never after a write (Paul, 2026-12-07); a restore ejects on its own.
    func eject(_ id: String) {
        guard let d = driveStates[id], card(d).eject.enabled else { return }
        do { try scheduler.take(id, for: "eject") } catch { say("\(error)", .error); return }
        driveStates[id]?.activity = .ejecting
        let what = d.tape ?? "the blank tape"
        say("Drive \(id) · ejecting \(what)")
        let drv = driver, identified = recentlyIdentified(d)
        Task.detached(priority: .userInitiated) {
            // The drive is looked at right after: « ejected » only when it answers empty.
            let r = Result { try TapeEject.ejectAndLook(driver: drv, drive: id, tape: d.tape, identified: identified) }
            await MainActor.run { self.ejected(id, what: what, r, holdsBefore: d.holds) }
        }
    }

    /// Reload: a cartridge ejected into the drive's mouth is loaded again on purpose, then identified
    /// (the only action that loads it; looks never do). The tape AlphaReplica ejected there is
    /// expected: another volume is named and not used.
    func reload(_ id: String) {
        guard let d = driveStates[id], card(d).reload.enabled else { return }
        guard case .ejected(let expected) = d.holds else { return }
        do { try scheduler.take(id, for: "reload") } catch { say("\(error)", .error); return }
        driveStates[id]?.activity = .checking
        say("Drive \(id) · reloading \(expected ?? "the ejected tape")")
        let drv = driver
        Task.detached(priority: .userInitiated) {
            let r = Result { try TapeLook.reload(driver: drv, drive: id) }
            await MainActor.run {
                self.driveStates[id]?.activity = nil
                switch r {
                case .success(let info):
                    let holds: TapeDriveScheduler.Holds = info.map { .tape($0.name) } ?? .blank
                    self.driveStates[id]?.holds = holds
                    self.driveStates[id]?.info = info
                    self.driveStates[id]?.problem = nil
                    self.driveStates[id]?.seen = Date()
                    self.scheduler.giveBack(id, holds: holds)
                    if let expected, info?.name != expected {
                        self.say("Drive \(id) reloaded \(info?.name ?? "a blank or non-LTFS tape"), not \(expected): it is not used for \(expected).", .warning)
                    } else {
                        self.say("Drive \(id) · \(info?.name ?? "a blank tape") reloaded")
                    }
                    self.tryStartWaiting()
                case .failure(let e as TapeError) where e.isNoTape:
                    self.driveStates[id]?.holds = .empty
                    self.scheduler.giveBack(id, holds: .empty)
                    self.say("Drive \(id): no tape to reload (it was taken out).", .warning)
                case .failure(let e):
                    self.scheduler.giveBack(id)
                    self.driveStates[id]?.holds = .unknown
                    self.driveStates[id]?.problem = "\(e)"
                    self.say("Drive \(id) could not be reloaded: \(e)", .error)
                }
            }
        }
    }

    /// The drive's tape was named by a look a moment ago (two minutes, the age docs/bridge.md § 7
    /// asks of a planner's view too): an eject need not mount it once more to read its name.
    func recentlyIdentified(_ d: DriveInfo, now: Date = Date()) -> Bool {
        d.tape != nil && d.mount == nil && (d.seen.map { now.timeIntervalSince($0) < 120 } ?? false)
    }

    private func ejected(_ id: String, what: String, _ r: Result<TapeEject.Outcome, Error>, holdsBefore: TapeDriveScheduler.Holds) {
        driveStates[id]?.activity = nil
        switch r {
        case .failure(let e as TapeError) where e.isDoesNotAnswer:
            // Refused before anything was done: the card keeps what it showed, so Mount stays offered
            // (mounting loads the cartridge on purpose; then Eject goes through).
            scheduler.giveBack(id, holds: holdsBefore)
            say("Drive \(id): \(what) was not ejected: \(e)", .error)
        case .success(let outcome):
            sawAfterEject(id, outcome)
            say("Drive \(id) · " + outcome.words(drive: id, tape: what).dropFirst("drive \(id): ".count), outcome.isEjected ? .info : .error)
            tryStartWaiting()
        case .failure(let e):
            // Refused, or failed half-way: what the drive holds is not known; it is looked at again.
            scheduler.giveBack(id)
            driveStates[id]?.holds = .unknown
            driveStates[id]?.info = nil
            say("Drive \(id): \(what) was not ejected: \(e)", .error)
        }
    }

    /// What the look after an eject found, for the card and the scheduler. A look that could not
    /// tell leaves the drive ejected as far as AlphaReplica knows: never looked at by a mount until
    /// the operator acts on it (Reload, or Check once the drive can be asked).
    private func sawAfterEject(_ id: String, _ outcome: TapeEject.Outcome) {
        driveStates[id]?.info = nil
        switch outcome {
        case .inMouth:
            let holds = TapeDriveScheduler.Holds.ejected(driver.ejectedTape(in: id)?.tape)
            driveStates[id]?.holds = holds
            driveStates[id]?.problem = nil
            driveStates[id]?.seen = Date()
            scheduler.giveBack(id, holds: holds)
        case .ejected:
            driveStates[id]?.holds = .empty
            driveStates[id]?.problem = nil
            driveStates[id]?.seen = Date()
            scheduler.giveBack(id, holds: .empty)
        case .stillIn(let t):
            let holds: TapeDriveScheduler.Holds = t.map { .tape($0) } ?? .blank
            driveStates[id]?.holds = holds
            driveStates[id]?.seen = Date()
            scheduler.giveBack(id, holds: holds)
        case .unknown(let why):
            if let t = driver.ejectedTape(in: id)?.tape {
                driveStates[id]?.holds = .ejected(t)
                driveStates[id]?.problem = nil
                driveStates[id]?.seen = Date()
                scheduler.giveBack(id, holds: .ejected(t))
                say("Drive \(id): \(why). It is taken as ejected: not looked at again until you act on it.", .warning)
            } else {
                driveStates[id]?.holds = .unknown
                driveStates[id]?.problem = why
                scheduler.giveBack(id)
            }
        }
    }

    /// Formats (or erases) the tape in `drive` (default: the selected one), then records it in the
    /// catalogue. `confirmed` is the volume the operator typed to erase (nil: a blank tape): the tape
    /// is read again under the drive's claim, and formatted only if it is that one. An erased tape's
    /// old catalogue entries are dropped: its files are gone.
    func format(_ f: TapeFormat, confirmed: String?, drive: String? = nil, done: @escaping (Error?) -> Void) {
        let id = drive ?? settings.drive
        guard let d = driveStates[id], d.isIdle, d.mount == nil else {
            done(TapeError("Drive \(id) is in use: nothing was formatted.")); return
        }
        // Never formatted without the catalogue: it must forget what the tape held and record its
        // format date (the CLI stops the same way).
        guard let catalog = catalogueFor(confirmed.map { "Erasing \($0)" } ?? "Formatting \(f.name)") else {
            done(TapeError("The tape catalogue is not open: nothing was formatted.")); return
        }
        do { try scheduler.take(id, for: "format") } catch { done(error); return }
        let drv = driver, gen = settings.generation
        driveStates[id]?.activity = .formatting
        say(confirmed.map { "Erasing \($0) in drive \(id) as \(f.name)…" } ?? "Formatting the tape in drive \(id) as \(f.name)…")
        Task.detached(priority: .userInitiated) {
            // The catalogue gets the tape and its format date; an erased tape's entries go.
            let r = Result { try TapeFormatting.format(f, drive: id, driver: drv, catalog: catalog, generation: gen, confirmed: confirmed) }
            await MainActor.run {
                self.driveStates[id]?.activity = nil
                switch r {
                case .success(let warnings):
                    self.say("\(f.name) formatted in drive \(id) (serial \(f.serial)\(f.netflix ? ", no compression" : "")).")
                    for w in warnings { self.say(w, .warning) }
                    self.scheduler.giveBack(id, holds: .tape(f.name))
                    self.driveStates[id]?.holds = .tape(f.name)
                    self.driveStates[id]?.info = nil
                    self.reloadTapes()
                    self.export()
                    self.checkDrives([id])   // its free space
                    done(nil)
                case .failure(let e):
                    self.scheduler.giveBack(id)
                    self.say("Format failed: \(e)", .error)
                    self.checkDrives([id])   // the screen may be showing an earlier tape: read the drive again
                    done(e)
                }
            }
        }
    }

    // MARK: Maintenance

    /// A firmware update takes every drive first (ITDT names drives its own way, so all of them):
    /// no look, probe, mount or job of this AlphaReplica touches a drive while ITDT may open it, and
    /// the drives' locks keep `replica` off too. Refused while any drive is in use. Returns the
    /// drives taken, for `endFirmwareUpdate`.
    func beginFirmwareUpdate() throws -> [String] {
        let ids = orderedDrives.map(\.id)
        if let busy = ids.first(where: { driveStates[$0].map { !$0.isIdle || $0.mount != nil } ?? false }) {
            throw TapeError("Drive \(busy) is in use: a firmware update waits until every drive is idle and unmounted.")
        }
        var taken: [String] = []
        do {
            for id in ids {
                try scheduler.take(id, for: "firmware")
                do { try driver.claim(drive: id) } catch { scheduler.giveBack(id, holds: driveStates[id]?.holds); throw error }
                taken.append(id)
                driveStates[id]?.activity = .firmware
            }
        } catch {
            endFirmwareUpdate(taken)
            throw error
        }
        return taken
    }

    /// The firmware update is over: the drives are given back and looked at again (a drive that was
    /// flashed is power-cycled: what it holds is not known).
    func endFirmwareUpdate(_ ids: [String]) {
        for id in ids {
            driver.release(drive: id)
            driveStates[id]?.activity = nil
            driveStates[id]?.holds = .unknown
            scheduler.giveBack(id)
        }
    }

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

    func addUnit(_ url: URL) { addUnits([url]) }

    /// Folders dropped or chosen with Browse, looked at in order (`TapeSameName.Queue`): one whose name
    /// or tape place an item already has stops the queue and opens the same-name sheet
    /// (`sameName`); the answer goes on with the rest.
    func addUnits(_ urls: [URL]) {
        var items = units
        let steps = dropQueue.add(urls, to: &items, sameNameContext)
        if items != units { units = items }
        applied(steps)
    }

    /// The question the same-name sheet asks (nil: no sheet).
    @Published private(set) var sameName: TapeSameName.Clash?
    /// The sheet's Merge: comparing the folders (how far), or why they cannot be merged (the sheet stays open).
    @Published var mergeState: MergeState?
    enum MergeState: Equatable { case comparing(TapeMerge.Progress), refused(String) }
    private var dropQueue = TapeSameName.Queue()
    /// Folders dropped with the one asked about, added after it.
    var foldersWaiting: Int { dropQueue.waiting.count }
    private var mergeStop: MergeStop?
    final class MergeStop: @unchecked Sendable {
        private let lock = NSLock(); private var stopped = false
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func stop() { lock.lock(); stopped = true; lock.unlock() }
    }

    var sameNameContext: TapeSameName.Context {
        TapeSameName.Context(inJobs: itemsInActiveJobs, isFromComposition: { [weak self] in self?.isFromComposition($0) ?? false },
                             allowedRoots: settings.archiveRoots)
    }

    /// Whether a listed item is one of the composition the list was planned from (its name is Cockpit's).
    func isFromComposition(_ u: TapeSession.Unit) -> Bool {
        guard let c = fromComposition, let t = ledger.track(c.id) else { return false }
        return t.ids.contains(Self.unitKey(u))
    }

    /// The sheet's answer. Throws, the sheet staying open, when a new name is not free or valid, or
    /// a merge no longer holds (the question then shows what is left: an item gone into a job offers
    /// Cancel and Rename only).
    func answerSameName(_ a: TapeSameName.Answer) throws {
        var items = units
        let steps: [TapeSameName.Step]
        do { steps = try dropQueue.answer(a, items: &items, sameNameContext) }
        catch { sameName = dropQueue.asking; throw error }
        mergeStop?.stop(); mergeStop = nil
        mergeState = nil
        if items != units { units = items }
        applied(steps)
    }

    /// The sheet's Merge: the folders compared file by file in the background (same-size files at
    /// one path hashed, xxh128; a file the history records taken from the other folder, too), the
    /// sheet showing how far; merged when nothing differs, else the sheet shows the list. The rest
    /// of the window (OFFLOAD, COPY) stays usable meanwhile; Stop, or the question answered or
    /// dropped, ends the comparison.
    func startMerge() {
        guard let c = dropQueue.refresh(items: units, sameNameContext) ?? sameName else { return }
        sameName = c
        guard c.canMerge, mergeStop == nil else { return }
        let sources = c.existing.sources + [c.folder]
        let ignore = app.settings.copyPreset.copyOptions(authors: []).extraIgnorePatterns
        let stop = MergeStop()
        mergeStop = stop
        mergeState = .comparing(TapeMerge.Progress())
        let tick = Throttled()
        Task.detached(priority: .utility) {
            let r = TapeMerge.compare(sources, extraIgnorePatterns: ignore, progress: { p in
                if tick.ready() { DispatchQueue.main.async { if self.mergeStop === stop { self.mergeState = .comparing(p) } } }
            }, shouldContinue: { !stop.isStopped })
            await MainActor.run {
                guard self.mergeStop === stop, self.sameName?.id == c.id else { return }
                self.mergeStop = nil
                if r.stopped { self.mergeState = nil; return }
                guard r.canMerge else { self.mergeState = .refused(r.refusal(name: c.existing.name) ?? "Cannot be merged."); return }
                do { try self.answerSameName(.merge(r)) } catch { self.mergeState = .refused("\(error)") }
            }
        }
    }

    /// The sheet's Stop: the comparison ends, the question stays (Cancel, Rename, or Merge again).
    func stopMerge() {
        mergeStop?.stop(); mergeStop = nil
        if case .comparing = mergeState { mergeState = nil }
    }

    /// The open question asked again (a job took the listed item since: no Merge any more).
    func refreshSameName() {
        guard sameName != nil else { return }
        if let c = dropQueue.refresh(items: units, sameNameContext) { sameName = c }
    }
    final class Throttled: @unchecked Sendable {
        private let lock = NSLock(); private var last = Date.distantPast
        func ready() -> Bool { lock.lock(); defer { lock.unlock() }; guard Date().timeIntervalSince(last) > 0.25 else { return false }; last = Date(); return true }
    }

    private func applied(_ steps: [TapeSameName.Step]) {
        for step in steps {
            switch step {
            case .added(let u): measure(u.source)
            case .renamed(let u, let old):
                say("\(u.source.path): written to the tape as “\(u.name)” (its name, “\(old)”, is another item's); the folder itself keeps its name.")
                measure(u.source)
            case .merged(let u, let folder):
                say("\(folder.path) merged into “\(u.name)”: \(u.sources.count) folders, one folder on the tape, \(ByteCount.format(u.bytes)).")
            case .cancelled(let f): say("\(f.path) was not added (same name as an item of the list).")
            case .refused(_, let why): say(why, .error)
            case .alreadyListed: break
            }
        }
        sameName = dropQueue.asking
        if sameName == nil { mergeState = nil }
    }

    /// The folder's size, once counted (a merged item's comes from its comparison and is kept).
    private func measure(_ url: URL) {
        Task.detached(priority: .utility) {
            let size = OffloadModel.folderSize(url)
            await MainActor.run { if let i = self.units.firstIndex(where: { $0.source == url && !$0.isMerged }) { self.units[i].bytes = size } }
        }
    }

    /// The questions still open are dropped (the list is being replaced).
    private func dropPendingFolders() {
        mergeStop?.stop(); mergeStop = nil; mergeState = nil
        let left = dropQueue.clear()
        sameName = nil
        if !left.isEmpty { say("\(left.count) folder\(left.count == 1 ? "" : "s") dropped earlier not added: \(left.map(\.lastPathComponent).joined(separator: ", ")).", .warning) }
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
                let unit = TapeSession.Unit(name: item.name, source: source, pathOnTape: onTape, bytes: item.bytes)
                // The list is replaced by the composition's items: each is checked against the ones
                // before it and against the items of jobs still running or waiting. Names are
                // Cockpit's: two alike are the planner's to fix, never renamed or merged here.
                if let why = TapeSameName.compositionProblem(unit, planned: planned, inJobs: itemsInActiveJobs) { throw TapePath.Refusal(why) }
                planned.append(unit)
            } catch {
                problems.append("\(item.name): \(error)")
            }
        }
        guard problems.isEmpty else {
            say("Composition “\(c.name)” refused, nothing was planned:", .error)
            for p in problems { say("✗ \(p)", .error) }
            return
        }
        ledger.begin(c, items: planned.map { .init(id: Self.unitKey($0), name: $0.name) })
        if ledger.track(c.id)?.reported == true {
            let refusal = ledger.refused.first { $0.id == c.id }?.refused
            say("Composition “\(c.name)” was reported to Cockpit already\(refusal.map { " (refused by the planner: \($0))" } ?? ""): what is written now is not reported again.", .warning)
        }
        // Items an earlier session of this composition archived are not written again.
        let archived = ledger.track(c.id)?.archived ?? []
        let done = planned.filter { archived.contains(Self.unitKey($0)) }
        dropPendingFolders()
        fromComposition = c
        units = planned.filter { !archived.contains(Self.unitKey($0)) }
        say("Composition “\(c.name)”\(c.author.map { " by \($0)" } ?? ""): \(c.items.count) items, \(ByteCount.format(c.bytes))")
        for u in units { say("  \(u.source.path) → tape:/\(u.pathOnTape)") }
        for u in done { say("  \(u.name): archived already by an earlier session, not written again") }
        if units.isEmpty { reportCompositionIfDone(c.id) }
    }

    /// The next new tape name: after every number the catalogue, the drives and the jobs know.
    func nextNewTapeName(_ n: Int) -> String {
        let prefix = settings.newTapePrefix
        // Erased names too: the export's erased.json still names them, and a planner may know them.
        let names = tapes.map(\.name) + erasedNames + driveStates.values.compactMap(\.tape) + jobs.filter { $0.kind != .restore }.flatMap(\.tapes)
        let used = names.compactMap { t -> Int? in t.hasPrefix(prefix) ? Int(t.dropFirst(prefix.count).prefix { $0.isNumber }) : nil }
        let next = (used.max() ?? 0) + 1 + n
        let digits = max(settings.padDigits, 1)
        return prefix + String(format: "%0\(digits)d", next)
    }

    /// Items of running or waiting write jobs (a list replaced by a composition may no longer hold them).
    var itemsInActiveJobs: [TapeSession.Unit] {
        jobs.filter { $0.phase.isActive && $0.kind != .restore }.flatMap(\.items)
    }
    /// What a new item is checked against (names and tape paths, `TapeItems`): the list, and the
    /// items of jobs still running or waiting.
    var itemsInUse: [TapeSession.Unit] {
        units + itemsInActiveJobs.filter { j in !units.contains { $0.source == j.source && $0.pathOnTape == j.pathOnTape } }
    }

    /// Films a running or waiting job already has: not planned again.
    var unitsInJobs: Set<String> {
        Set(jobs.filter { $0.phase.isActive && $0.kind != .restore }.flatMap { $0.items.map(\.name) })
    }
    var unitsToPlan: [TapeSession.Unit] { units.filter { !unitsInJobs.contains($0.name) } }

    /// What a tape has room for: what the tape itself said at the last look (its free space less
    /// the index reserve); else the catalogue's count; else a whole tape.
    func usableFree(_ tape: String, info: TapeInfo?) -> UInt64 {
        if let f = info?.usableFree, info?.name == tape { return f }
        if let known = tapes.first(where: { $0.name == tape }) {
            let usable = UInt64(Double(known.capacity > 0 ? known.capacity : LTOGeneration.capacity[settings.generation] ?? 0) * (1 - LTOGeneration.indexReserve))
            return usable > known.used ? usable - known.used : 0
        }
        return LTOGeneration.usable(settings.generation)
    }

    /// *One drive*: the selected drive's tape first (if it has room), then new tapes.
    var plan: TapePlanner.Plan {
        var available: [TapePlanner.Tape] = []
        if let t = loadedTape { available.append(.init(name: t, free: usableFree(t, info: selectedDrive?.info))) }
        return TapePlanner.plan(units: unitsToPlan.map { .init(id: $0.name, bytes: $0.bytes) }, tapes: available,
                                newTapeCapacity: LTOGeneration.usable(settings.generation),
                                newTapeName: { self.nextNewTapeName($0) })
    }

    /// *One drive*: the assignment that can be written now: the selected drive's tape (or a blank tape for the first new one).
    var writableNow: TapePlanner.Assignment? {
        guard let d = selectedDrive, d.isIdle, !waitingJobs.contains(where: { $0.drives.contains(d.id) }) else { return nil }
        let p = plan
        if let t = loadedTape { return p.assignments.first { $0.tape == t } }
        if d.holds == .blank { return p.assignments.first { $0.isNew } }
        return nil
    }

    var writeMode: TapeWriteMode {
        get { TapeWriteMode(rawValue: settings.writeMode) ?? .single }
        set { app.settings.tape.writeMode = newValue.rawValue }
    }

    /// Drives a new session may use: idle, checked, no job waiting for them (the selected one first).
    var freeDrives: [DriveInfo] {
        let reserved = Set(waitingJobs.flatMap(\.drives))
        let list = orderedDrives.filter { $0.isIdle && $0.holds != .unknown && !reserved.contains($0.id) }
        return list.filter { $0.id == settings.drive } + list.filter { $0.id != settings.drive }
    }

    /// The tape a drive gives the plan: the one in it, or a new one (blank in it, or to insert).
    private func planTape(_ d: DriveInfo, newIndex: inout Int) -> TapePlanner.Tape? {
        switch d.holds {
        case .tape(let t): return .init(name: t, free: usableFree(t, info: d.info))
        case .blank, .empty, .ejected:
            defer { newIndex += 1 }
            return .init(name: nextNewTapeName(newIndex), free: LTOGeneration.usable(settings.generation), isNew: true)
        case .unknown: return nil
        }
    }

    private func missing(_ d: DriveInfo, _ t: TapePlanner.Tape) -> [String] {
        if t.isNew { return d.holds == .blank ? [] : ["Insert a blank tape in drive \(d.id) (\(t.name))"] }
        return d.holds == .tape(t.name) ? [] : ["Insert \(t.name) in drive \(d.id)"]
    }

    /// What Start writes, in the mode chosen: one session per tape (*One drive*, *Spread*), or one
    /// session on two tapes (*Duplicate*).
    var writePlan: WritePlan {
        let us = unitsToPlan.map { TapePlanner.Unit(id: $0.name, bytes: $0.bytes) }
        guard !us.isEmpty else { return WritePlan() }
        switch writeMode {
        case .single:
            let p = plan
            let now = writableNow?.tape
            let id = settings.drive
            let sessions = p.assignments.map { a in
                PlannedSession(mode: .single, drives: [id], tapes: [a.tape], isNew: [a.isNew], units: a.units, bytes: a.bytes,
                               missing: a.tape == now ? [] : [a.isNew ? "Insert a blank tape in drive \(id) (\(a.tape))" : "Insert \(a.tape) in drive \(id)"])
            }
            var problem: String?
            if let d = selectedDrive, !d.isIdle { problem = "Drive \(id) is busy: \(card(d).state.lowercased())" }
            else if selectedDrive == nil { problem = "Check the drives first" }
            return WritePlan(sessions: sessions, leftOver: p.tooBig, problem: problem)
        case .spread:
            let free = freeDrives
            var k = 0
            let pairs = free.compactMap { d in planTape(d, newIndex: &k).map { (d, $0) } }
            guard pairs.count >= 2 else {
                return WritePlan(leftOver: us.map(\.id), problem: "Spread needs two free drives (\(pairs.count) now): check the drives, or wait for a session to end.")
            }
            let p = TapePlanner.spread(units: us, tapes: pairs.map(\.1))
            let sessions = zip(pairs, p.assignments).filter { !$0.1.units.isEmpty }.map { x, a in
                PlannedSession(mode: .spread, drives: [x.0.id], tapes: [a.tape], isNew: [a.isNew], units: a.units, bytes: a.bytes, missing: missing(x.0, x.1))
            }
            return WritePlan(sessions: sessions, leftOver: p.tooBig)
        case .duplicate:
            let free = freeDrives
            var k = 0
            let pairs = Array(free.compactMap { d in planTape(d, newIndex: &k).map { (d, $0) } }.prefix(2))
            guard pairs.count == 2 else {
                return WritePlan(leftOver: us.map(\.id), problem: "Duplicate needs two free drives (\(pairs.count) now): check the drives, or wait for a session to end.")
            }
            let p = TapePlanner.duplicate(units: us, tapes: pairs.map(\.1))
            guard let a = p.assignments.first, !a.units.isEmpty else { return WritePlan(leftOver: p.tooBig) }
            return WritePlan(sessions: [PlannedSession(mode: .duplicate, drives: pairs.map(\.0.id), tapes: p.assignments.map(\.tape),
                                                      isNew: p.assignments.map(\.isNew), units: a.units, bytes: a.bytes,
                                                      missing: pairs.flatMap { missing($0.0, $0.1) })],
                             leftOver: p.tooBig)
        }
    }

    /// Why Start cannot be pressed now (nil: it can).
    var startProblem: String? {
        if catalog == nil { return catalogueProblem ?? "The tape catalogue is opening" }
        if unitsToPlan.isEmpty { return units.isEmpty ? "Drop folders to archive on the left" : "Every film is in a session" }
        if unitsToPlan.contains(where: { $0.bytes == 0 }) { return "Measuring the films…" }
        let p = writePlan
        if let why = p.problem { return why }
        guard let first = p.sessions.first else { return "No film fits on a tape: split it into folders" }
        if writeMode == .single, !p.sessions.contains(where: \.isReady) { return first.missing.first }
        return nil
    }

    /// Start: the planned sessions. *One drive* writes the tape that is ready; *Spread* starts every
    /// tape whose drive is ready and lets the others wait for their tape; *Duplicate* starts once
    /// both tapes are in.
    func start() {
        guard startProblem == nil, catalogueFor("Writing") != nil else { return }
        let p = writePlan
        switch writeMode {
        case .single: if let s = p.sessions.first(where: \.isReady) { launch(s) }
        case .spread: for s in p.sessions { launch(s) }
        case .duplicate: if let s = p.sessions.first { launch(s) }
        }
    }

    /// The self-test's and the CLI-like entry: *One drive*, the selected drive's tape.
    func write() {
        guard let a = writableNow else { return }
        launch(PlannedSession(mode: .single, drives: [settings.drive], tapes: [a.tape], isNew: [a.isNew], units: a.units, bytes: a.bytes, missing: []))
    }

    private func launch(_ s: PlannedSession) {
        let items = units.filter { s.units.contains($0.name) }
        let job = TapeJob(kind: s.mode == .duplicate ? .duplicate : .write, mode: s.mode, tapes: s.tapes, drives: s.drives, items: items,
                          isNew: s.isNew, phase: s.isReady ? .preparing : .waiting(s.missing.joined(separator: " · ")),
                          alreadyUsed: s.tapes.map { t in tapes.first { $0.name == t }?.used ?? 0 })
        // Only a job that writes items of the composition reports to it (not one of folders dropped by hand).
        if let c = fromComposition, let ids = ledger.track(c.id)?.ids, items.contains(where: { ids.contains(Self.unitKey($0)) }) {
            job.composition = c
        }
        jobs.insert(job, at: 0)
        refreshSameName()
        if s.isReady { run(job) }
        else {
            say("\(job.title): waiting — \(s.missing.joined(separator: "; "))", .warning)
            ensureWaitTimer()
        }
    }

    /// The log line's prefix: the drive(s) and tape(s).
    func prefix(_ job: TapeJob) -> String {
        job.kind == .restore ? "Restore from \(job.tapes.first ?? "")"
            : zip(job.drives, job.tapes).map { "Drive \($0) · \($1)" }.joined(separator: " + ")
    }

    private func run(_ job: TapeJob) {
        guard let catalog = catalogueFor("Writing \(job.title)") else { job.phase = .failed("The tape catalogue is not open"); return }
        // A drive this AlphaReplica mounted read-only to browse is handed over to the job (below:
        // unmounted under the job's own claim).
        let browse = job.drives.filter { if case .readOnly? = driveStates[$0]?.mount { return true }; return false }
        var taken: [String] = []
        for d in job.drives {
            do { try scheduler.take(d, for: job.id.uuidString, handingOver: browse.contains(d) ? ["mount"] : []); taken.append(d) } catch {
                for t in taken { scheduler.giveBack(t, holds: driveStates[t]?.holds) }
                job.phase = .failed("\(error)")
                job.finished = Date()
                say("\(job.title): \(error)", .error)
                return
            }
        }
        for d in job.drives { driveStates[d]?.activity = .preparing }
        job.phase = .preparing
        let s = TapeSession(driver: driver, catalog: catalog)
        s.holdFullSpeed = settings.fullSpeed
        job.session = s
        startTicker()
        // TAPE has no project: COPY's checksums and the operator in the preferences.
        var opts = app.settings.copyPreset.copyOptions(authors: app.author(for: .copy).map { [$0] } ?? [])
        opts.incremental = true
        let drv = driver, gen = settings.generation, roots = settings.archiveRoots
        let items = job.items, tapes = job.tapes, drives = job.drives, isNew = job.isNew, duplicate = job.kind == .duplicate
        say("\(prefix(job)): \(items.count) film\(items.count == 1 ? "" : "s")\(duplicate ? ", two copies" : "")\(isNew.contains(true) ? " (new tape\(isNew.filter { $0 }.count > 1 ? "s" : ""))" : "")")
        Task.detached(priority: .userInitiated) {
            // A tape this AlphaReplica mounted to browse is unmounted first, under a claim the job keeps
            // until it is over: the session mounts it for writing, and nothing takes the drive between.
            var handed: [String] = []
            defer { for b in handed { drv.release(drive: b) } }
            do { for b in browse { try drv.takeOverBrowseMount(drive: b); handed.append(b) } }
            catch {
                // The browse mounts not handed over are still there, still this AlphaReplica's: their
                // cards keep them (Unmount), and they are browse mounts again.
                let e = error, kept = Set(browse).subtracting(handed)
                await MainActor.run { self.finished(job, .failure(TapeError("The tape mounted to browse could not be unmounted for the session: \(e)")), keptMounts: kept) }
                return
            }
            if !browse.isEmpty { await MainActor.run { for b in browse { self.driveStates[b]?.mount = nil } } }
            s.tookOver = Set(handed)
            let handler: (TapeSession.Event) -> Void = { e in DispatchQueue.main.async { self.handle(e, job) } }
            let r: Result<[TapeSession.Result], Error>
            if duplicate {
                let targets = tapes.indices.map { TapeSession.Target(tape: tapes[$0], drive: drives[$0], formatIfBlank: isNew[$0]) }
                r = Result { try s.writeDuplicate(units: items, targets: targets, generation: gen, options: opts, allowedSourceRoots: roots, onEvent: handler).results }
            } else {
                r = Result { [try s.write(units: items, to: tapes[0], drive: drives[0], generation: gen, formatIfBlank: isNew[0], options: opts,
                                          allowedSourceRoots: roots, onEvent: handler)] }
            }
            await MainActor.run { self.finished(job, r) }
        }
    }

    private func handle(_ e: TapeSession.Event, _ job: TapeJob) {
        switch e {
        case .status(let t):
            say("\(prefix(job)) · \(t)")
            if t.hasPrefix("Writing the LTFS index") { job.phase = .indexing }
            if t.hasPrefix("Unmounting") {
                job.phase = .unmounting
                for (i, d) in job.drives.enumerated() where t.contains(job.tapes[i]) { driveStates[d]?.activity = .unmounting }
            }
            if t.contains(" stopped: ") { say("\(prefix(job)) · \(t)", .error) }
        case .unit(let u, .progress(let p)):
            for i in job.tapes.indices {
                var q = p
                if job.kind == .duplicate { q.destinationBytes = [p.destinationBytes.count > i ? p.destinationBytes[i] : 0] }
                job.progress[i].update(item: u, q)
            }
            job.currentFile = p.currentFile
            job.filesDone = p.filesDone; job.filesTotal = p.totalFiles
            let reading = p.phase == .verifying || p.phase == .healing
            if reading { job.phase = .readingBack; if job.readBackStarted == nil { job.readBackStarted = Date() } }
            else if p.phase == .copying { job.phase = .writing; if job.writeStarted == nil { job.writeStarted = Date() } }
            for (i, d) in job.drives.enumerated() where driveStates[d]?.activity != .unmounting {
                let rate = job.progress[i].rate
                driveStates[d]?.activity = reading ? .verifying(bytesPerSecond: rate) : .writing(bytesPerSecond: rate)
                driveStates[d]?.mount = .readWrite
            }
        case .unit(let u, .fileFailed(let dest, let f)):
            say("\(prefix(job)) · \(u)\(job.kind == .duplicate && dest < job.tapes.count ? " on \(job.tapes[dest])" : ""): \(f)", .error)
        case .unit(let u, .warning(let w)): say("\(prefix(job)) · \(u): \(w)", .warning)
        default: break
        }
    }

    /// `keptMounts`: drives whose browse mount the job could not take over (finding C): they keep
    /// their mount, what they hold, and their use as a browse mount.
    private func finished(_ job: TapeJob, _ r: Result<[TapeSession.Result], Error>, keptMounts: Set<String> = []) {
        if case .failure(let e as TapeError) = r, e.isNotReady, keptMounts.isEmpty { waitAgain(job, e); return }
        job.session = nil
        job.finished = Date()
        for i in job.tapes.indices { job.progress[i].tick() }
        for (i, d) in job.drives.enumerated() {
            driveStates[d]?.activity = nil
            if keptMounts.contains(d) {
                scheduler.giveBack(d, holds: driveStates[d]?.holds)
                try? scheduler.take(d, for: "mount")
                continue
            }
            driveStates[d]?.mount = nil
            driveStates[d]?.info = nil   // its free space changed: the catalogue tells until the next look
            // The drive holds the job's tape only when its session ended with that tape identified and
            // cleanly unmounted; a tape that left, or one still mounted, is looked at again.
            if case .success(let results) = r, i < results.count, results[i].stopped == nil, results[i].unresolved.isEmpty {
                driveStates[d]?.holds = .tape(job.tapes[i])
                scheduler.giveBack(d, holds: .tape(job.tapes[i]))
            } else {
                driveStates[d]?.holds = .unknown
                scheduler.giveBack(d)
            }
        }
        switch r {
        case .failure(let e):
            job.phase = .failed("\(e)")
            say("\(prefix(job)): \(e)", .error)
            reloadTapes()   // items sealed before the session stopped are in the catalogue
            export()        // and Cockpit reads them from the export
            Notifier.post(title: "Tape session stopped", body: "\(e)", failure: true, settings: app.settings.notifications)
        case .success(let results):
            for (i, res) in results.enumerated() where i < job.tapes.count {
                job.sealed[i] = res.sealedUnits
                job.failed[i] = Dictionary(res.failedUnits.map { ($0.unit, $0.why) }, uniquingKeysWith: { a, _ in a })
                for (u, why) in res.failedUnits { say("\(job.tapes[i]): \(u) not archived: \(why)", .error) }
                for w in res.warnings { say(w, .warning) }
                if let why = res.stopped { say("\(job.tapes[i]): session stopped: \(why)", .error) }
            }
            let all = job.sealedEverywhere
            let n = job.items.count
            if all.count == n {
                job.phase = .sealed(Date())
                say("\(prefix(job)) sealed: \(all.joined(separator: ", "))\(job.kind == .duplicate ? " (on both tapes)" : "")")
            } else if all.isEmpty {
                job.phase = .failed(job.kind == .duplicate ? "No film is sealed on both tapes" : "Nothing was archived")
                say("\(prefix(job)): nothing archived", .error)
            } else {
                job.phase = .partial("\(all.count) of \(n) archived")
                say("\(prefix(job)): \(all.count) of \(n) archived\(job.kind == .duplicate ? " on both tapes" : "")", .error)
            }
            // A film leaves the list once archived (a duplicate's: sealed on both tapes). Names are
            // unique in a job (`TapeItems`): the job's own items are the ones that leave.
            let archivedKeys = Set(job.items.filter { all.contains($0.name) }.map(Self.unitKey))
            if let c = job.composition { compositionJobEnded(job, c) }
            units.removeAll { archivedKeys.contains(Self.unitKey($0)) }
            reloadTapes()
            export()
            for (i, t) in job.tapes.enumerated() where !job.sealed[i].isEmpty { writeLabel(t) }
            Notifier.post(title: all.count == n ? "\(job.title) written and verified" : "\(job.title) needs attention",
                          body: "\(all.count) of \(n) items archived\(job.kind == .duplicate ? " on both tapes" : "").", failure: all.count != n,
                          settings: app.settings.notifications)
        }
        if case .failure = r, let c = job.composition { compositionJobEnded(job, c) }
        stopTickerIfIdle()
        tryStartWaiting()
    }

    /// A job refused before anything was loaded or mounted because a drive did not say what it
    /// holds (`TapeLook.prepareForJob`): it waits again, its drives given back as they were, and is
    /// tried again once the drive is looked at (not before `waitAgainAfter`). Said once.
    static let waitAgainAfter: TimeInterval = 15
    private func waitAgain(_ job: TapeJob, _ e: TapeError) {
        job.session = nil
        for d in job.drives {
            driveStates[d]?.activity = nil
            scheduler.giveBack(d, holds: driveStates[d]?.holds)
            scheduler.lookSoon(d)
        }
        job.notBefore = Date().addingTimeInterval(Self.waitAgainAfter)
        job.phase = .waiting("\(e)")
        if job.lastProblem != "\(e)" { job.lastProblem = "\(e)"; say("\(job.title): \(e)", .warning) }
        stopTickerIfIdle()
        ensureWaitTimer()
    }

    /// Stop: every running session (the top bar).
    func stop() { for j in jobs where j.phase.isActive { stop(j) } }

    /// Stop one job: a waiting job is cancelled, a running session stops after the buffer in flight.
    func stop(_ job: TapeJob) {
        if job.phase.isWaiting {
            job.phase = .stopped
            job.finished = Date()
            say("\(job.title): cancelled before it started")
            if let c = job.composition { reportCompositionIfDone(c.id) }
            return
        }
        job.session?.cancel()
    }

    /// The job running or waiting on a drive.
    func job(on drive: String) -> TapeJob? { jobs.first { $0.phase.isActive && $0.drives.contains(drive) } }

    func clearFinished() { jobs.removeAll { !$0.phase.isActive } }

    private func startTicker() {
        guard sessionTicker == nil else { return }
        sessionTicker = Timer.scheduledTimer(withTimeInterval: TapeSessionProgress.pointInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for j in self.jobs where j.phase.isActive && !j.phase.isWaiting { for i in j.progress.indices { j.progress[i].tick() } }
            }
        }
    }

    private func stopTickerIfIdle() {
        if !jobs.contains(where: { $0.phase.isActive && !$0.phase.isWaiting }) { sessionTicker?.invalidate(); sessionTicker = nil }
    }

    // MARK: Waiting for tapes

    private func ensureWaitTimer() {
        guard waitTimer == nil else { return }
        // Simulated tapes arrive at once; real drives are looked at as the scheduler says (an empty
        // drive every 15 s, one holding another tape every 5 minutes or when Check is pressed).
        if isSimulated { scheduler.emptyEvery = 1; scheduler.otherTapeEvery = 2 }
        waitTimer = Timer.scheduledTimer(withTimeInterval: isSimulated ? 1 : 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollWaiting() }
        }
    }

    private func pollWaiting() {
        guard !waitingJobs.isEmpty else { waitTimer?.invalidate(); waitTimer = nil; return }
        tryStartWaiting()
        guard !driveStates.values.contains(where: { $0.activity == .checking }) else { return }
        let look = scheduler.drivesToLook().filter { driveStates[$0].map { $0.isIdle && $0.mount == nil } ?? false }
        if !look.isEmpty { checkDrives(look) }
    }

    /// Jobs whose tapes are now where they need to be start. A named tape is used in whichever idle
    /// drive holds it; a new tape is the blank one in the drive proposed for it.
    func tryStartWaiting() {
        let now = Date()
        for job in jobs.reversed() where job.phase.isWaiting && (job.notBefore.map { $0 <= now } ?? true) {
            func ready(_ id: String, _ i: Int) -> Bool {
                guard let d = driveStates[id], d.isIdle else { return false }
                // The tape AlphaReplica ejected there, still in the mouth, is loaded again by the job.
                return job.isNew.count > i && job.isNew[i] ? d.holds == .blank : (d.holds == .tape(job.tapes[i]) || d.holds == .ejected(job.tapes[i]))
            }
            func holding(_ tape: String) -> String? {
                let busy = Set(jobs.filter { $0 !== job && $0.phase.isActive }.flatMap(\.drives))
                return orderedDrives.first { $0.isIdle && ($0.tape == tape || $0.holds == .ejected(tape)) && !busy.contains($0.id) }?.id
            }
            switch job.kind {
            case .restore:
                // Restores into one folder run one after the other, never at once (Fable's review,
                // 2026-12-08: two at once into one folder fail on a shared folder, and their ascmhl/
                // generations overwrite each other).
                let into = job.destination?.standardizedFileURL.path
                let sameFolderBusy = jobs.contains { $0 !== job && $0.kind == .restore && $0.phase == .restoring
                                                     && $0.destination?.standardizedFileURL.path == into }
                if let d = holding(job.tapes[0]) {
                    if sameFolderBusy { job.phase = .waiting("\(job.tapes[0]) is in drive \(d): waits for the restore into the same folder") }
                    else { job.drives = [d]; runRestore(job) }
                }
            case .write:
                if !job.isNew[0], let d = holding(job.tapes[0]) { job.drives = [d] }
                if ready(job.drives[0], 0) { run(job) }
            case .duplicate:
                if job.drives.indices.allSatisfy({ ready(job.drives[$0], $0) }) { run(job) }
            }
        }
    }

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

    /// Label: the case insert of the tape (PDF), opened to print.
    func printLabel(_ tape: String) {
        writeLabel(tape)
        if let l = lastLabel, l.lastPathComponent == "\(TapeName.safeFileName(tape)).pdf" { NSWorkspace.shared.open(l) }
        else { say("\(tape): no label yet (the catalogue has nothing on it).", .warning) }
    }

    // MARK: Restore

    /// Restores what is ticked into `destination`, one restore per tape (each from the idle drive that
    /// holds its tape, else once it is inserted: the job waits). Ticked folders are read whole, with
    /// their structure kept. Read-only mount; the files are proved against the catalogue; then the
    /// tape is ejected (Paul's decision 4: after a restore, never after a write).
    func restoreSelected(to destination: URL) {
        guard let catalog = catalogueFor("Restore") else { return }
        guard !restoreSelection.isEmpty else { say("Tick the folders or files to restore.", .warning); return }
        for tape in restoreSelection.tapes {
            if isLive(tape) {
                queueLiveRestore(tape, items: restoreSelection.items.filter { $0.tape == tape }, to: destination)
                continue
            }
            let tree: TapeTree
            if let t = trees[tape] { tree = t }
            else {
                do { tree = TapeTree(tape: tape, rows: try catalog.files(onTape: tape)) }
                catch { say("Restore from \(tape): the catalogue cannot be read (\(error)). Nothing was done for it.", .error); continue }
            }
            let (paths, files) = restoreSelection.restore(onTape: tape, tree: tree)
            guard !paths.isEmpty, !files.isEmpty else {
                say("Restore from \(tape): the catalogue lists none of what was ticked any more.", .warning); continue
            }
            queueRestore(tape: tape, paths: paths, files: files, expected: nil, to: destination)
        }
        restoreSelection.removeAll()
    }

    /// One restore job: `files` are what it reads, `expected` what they are checked against when it
    /// is not the catalogue (a Cockpit tape: what Cockpit gave).
    func queueRestore(tape: String, paths: [String], files: [TapeCatalog.FileRow], expected: [TapeCatalog.FileRow]?, to destination: URL) {
        let total = files.reduce(UInt64(0)) { $0 + $1.size }
        let job = TapeJob(kind: .restore, mode: .single, tapes: [tape], drives: [],
                          items: [TapeSession.Unit(name: "restore", source: destination, pathOnTape: "", bytes: total)], isNew: [false],
                          phase: .waiting("Insert \(tape) in a free drive"))
        job.restoreFiles = files
        job.restorePaths = paths
        job.expectedFiles = expected
        job.destination = destination
        jobs.insert(job, at: 0)
        tryStartWaiting()
        if job.phase.isWaiting {
            say("Restore of \(files.count) file\(files.count == 1 ? "" : "s") from \(tape): insert \(tape) in a free drive.", .warning)
            ensureWaitTimer()
        }
    }

    private func runRestore(_ job: TapeJob) {
        guard let d = job.drives.first, let tape = job.tapes.first, let destination = job.destination,
              let catalog = catalogueFor("Restore from \(job.tapes.first ?? "")") else { return }
        let browse: Bool = { if case .readOnly? = driveStates[d]?.mount { return true }; return false }()
        do { try scheduler.take(d, for: job.id.uuidString, handingOver: browse ? ["mount"] : []) } catch {
            // Said once, not at every poll while the job waits.
            if job.lastProblem != "\(error)" { job.lastProblem = "\(error)"; say("\(job.title): \(error)", .error) }
            return
        }
        job.lastProblem = nil
        // Named by the look that found it a moment ago, or mounted by this AlphaReplica to browse.
        let identified = browse || driveStates[d].map { recentlyIdentified($0) && $0.tape == tape } == true
        driveStates[d]?.activity = .restoring
        job.phase = .restoring
        startTicker()
        let drv = driver, paths = job.restorePaths.isEmpty ? job.restoreFiles.map(\.path) : job.restorePaths, expected = job.expectedFiles
        say("Drive \(d) · \(tape): restoring \(job.restoreFiles.count) file\(job.restoreFiles.count == 1 ? "" : "s") to \(destination.path)")
        Task.detached(priority: .userInitiated) {
            var handed = false
            defer { if handed { drv.release(drive: d) } }
            var r: Result<TapeRestore.Result, Error>
            var mountKept = false
            do {
                if browse {
                    do { try drv.takeOverBrowseMount(drive: d) } catch { mountKept = true; throw error }
                    handed = true
                    await MainActor.run { self.driveStates[d]?.mount = nil }
                }
                // One read-only mount; once verified, the tape is ejected and the drive asked (without
                // loading anything) whether it came out. A failed restore leaves the tape in the drive.
                r = Result {
                    try TapeRestore.restore(paths: paths, tape: tape, drive: d, driver: drv, catalog: catalog, destination: destination,
                                            identified: identified, tookOver: handed, expected: expected) { e in
                        if case .progress(let p) = e { DispatchQueue.main.async { job.progress[0].update(item: "restore", p); job.currentFile = p.currentFile } }
                    }
                }
            } catch { r = .failure(error) }
            // The eject claims the drive exclusively: once the handed-over claim is given back.
            if handed { drv.release(drive: d); handed = false }
            if case .success(var res) = r, res.isVerified || TapeRestore.ejectAfterFailedRestore {
                await MainActor.run { job.phase = .ejecting; self.driveStates[d]?.activity = .ejecting }
                TapeRestore.ejectIfDue(&res, tape: tape, drive: d, driver: drv)
                r = .success(res)
            }
            let result = r, kept = mountKept
            await MainActor.run { self.restored(job, drive: d, result, browseMountKept: kept) }
        }
    }

    /// A restore is over. Verified: the tape was ejected (what the drive said is shown). Failed or not
    /// verified: the tape stays in the drive (Paul, 2026-12-08: it can be restored again without being
    /// loaded back), and nothing looks at the drive. `browseMountKept`: the browse mount could not be
    /// handed over; it is still there.
    private func restored(_ job: TapeJob, drive d: String, _ r: Result<TapeRestore.Result, Error>, browseMountKept: Bool) {
        if case .failure(let e as TapeError) = r, e.isNotReady, !browseMountKept { waitAgain(job, e); return }
        let tape = job.tapes[0]
        job.finished = Date()
        driveStates[d]?.activity = nil
        var ejected: TapeEject.Outcome?
        switch r {
        case .success(let res):
            ejected = res.ejected
            // A Cockpit tape consulted live is checked against what Cockpit gave (docs/bridge.md § 1c).
            let ref = job.expectedFiles != nil ? "Cockpit's catalogue" : "the catalogue"
            let unchecked = res.withoutHash > 0 ? " (\(res.withoutHash) without a hash in \(ref): checked against the tape only)" : ""
            if res.isVerified {
                job.phase = .sealed(Date())
                job.summary = "\(res.copy.fileCount) files restored to \(job.destination?.path ?? "") and verified against \(ref)\(unchecked)"
                say("Restored \(res.copy.fileCount) files from \(tape) to \(job.destination?.path ?? ""), verified against \(ref)\(unchecked)")
            } else {
                let why = !res.catalogMismatches.isEmpty ? "\(res.catalogMismatches.count) file\(res.catalogMismatches.count == 1 ? "" : "s") differ from what was archived"
                    : !res.notRestored.isEmpty ? "\(res.notRestored.count) file\(res.notRestored.count == 1 ? "" : "s") \(ref) lists did not come back"
                    : !res.notInCatalogue.isEmpty ? "\(res.notInCatalogue.count) file\(res.notInCatalogue.count == 1 ? " is" : "s are") on the tape but not in \(ref)"
                    : res.nothingFound ? "nothing of what was asked is on the tape" : "the copy is not sealed"
                job.phase = .failed("Not verified: \(why)")
                say("Restore from \(tape) is NOT verified (\(why)); \(tape) stays in drive \(d)", .error)
                for m in res.catalogMismatches.prefix(10) { say("✗ \(m) differs from what was archived", .error) }
                for m in res.notRestored.prefix(10) { say("✗ \(m) is in \(ref) but was not restored", .error) }
                for m in res.notInCatalogue.prefix(10) {
                    say("! \(m) was restored and checked against the tape, but \(ref) does not list it (an item never sealed?)", .warning)
                }
            }
            for w in res.copy.warnings.prefix(20) { say(w, .warning) }
            for w in res.warnings { say(w, .warning) }
        case .failure(let e):
            job.phase = .failed("\(e)")
            say("Restore failed: \(e). \(browseMountKept ? "\(tape) stays mounted read-only in drive \(d)" : "Nothing was ejected: the tape stays in drive \(d)").", .error)
        }
        if let ejected {
            sawAfterEject(d, ejected)
            switch ejected {
            case .ejected, .inMouth: say("Drive \(d) · " + ejected.words(drive: d, tape: tape).dropFirst("drive \(d): ".count))
            case .stillIn, .unknown: say("Drive \(d): " + ejected.words(drive: d, tape: tape).dropFirst("drive \(d): ".count) + "; take it out by hand.", .warning)
            }
        } else if browseMountKept {
            scheduler.giveBack(d, holds: driveStates[d]?.holds)
            try? scheduler.take(d, for: "mount")
        } else if let root = stillMounted(r) {
            // The restore's mount could not be unmounted: still this AlphaReplica's, read-only. The
            // card offers Unmount (LTFS writes the index then), as for a browse mount.
            driveStates[d]?.holds = .tape(tape)
            driveStates[d]?.mount = .readOnly(root)
            scheduler.giveBack(d, holds: .tape(tape))
            try? scheduler.take(d, for: "mount")
            say("Drive \(d) · \(tape) is still mounted read-only: unmount it from its card before taking it out.", .warning)
        } else {
            // Not ejected, nothing looked at: the drive holds what it held, unless the error says the
            // tape is not the one asked (then it is looked at again).
            if case .failure(let e) = r, "\(e)".contains("Insert \(tape)") || "\(e)".contains("the volume there is") {
                driveStates[d]?.holds = .unknown
                scheduler.giveBack(d)
            } else {
                // A cartridge the job loaded back from the drive's mouth is loaded now.
                if case .ejected? = driveStates[d]?.holds, driver.ejectedTape(in: d) == nil { driveStates[d]?.holds = .tape(tape) }
                scheduler.giveBack(d, holds: driveStates[d]?.holds)
            }
        }
        stopTickerIfIdle()
        tryStartWaiting()
    }

    /// Where a restore's mount stayed when it could not be unmounted (nil: unmounted, or never mounted).
    private func stillMounted(_ r: Result<TapeRestore.Result, Error>) -> URL? {
        switch r {
        case .success(let res): return res.stillMounted
        case .failure(let e as TapeRestore.StillMounted): return e.root
        case .failure: return nil
        }
    }

    // MARK: Cockpit (version 1)

    /// A job of composition `c` is over: what it sealed is kept (by item id), and the composition is
    /// reported once nothing more of it can happen.
    private func compositionJobEnded(_ job: TapeJob, _ c: CockpitBridge.Composition) {
        guard let ids = ledger.track(c.id)?.ids else { return }
        let mine = job.items.filter { ids.contains(Self.unitKey($0)) }
        let key = Dictionary(mine.map { ($0.name, Self.unitKey($0)) }, uniquingKeysWith: { a, _ in a })
        ledger.jobEnded(c.id, .init(tapes: job.tapes, sealed: job.sealed.map { $0.compactMap { key[$0] } }, items: mine.map(Self.unitKey),
                                    duplicate: job.kind == .duplicate))
        reportCompositionIfDone(c.id)
        if let t = ledger.track(c.id), !t.reported, !jobs.contains(where: { $0.phase.isActive && $0.composition?.id == c.id }) {
            let left = units.filter { t.ids.contains(Self.unitKey($0)) && !t.archived.contains(Self.unitKey($0)) }.map(\.name)
            if !left.isEmpty {
                say("Composition “\(c.name)”: \(left.joined(separator: ", ")) not archived yet, still in the list. Write \(left.count == 1 ? "it" : "them") again, or remove \(left.count == 1 ? "it" : "them") from the list: Cockpit is told once nothing of the composition is left to try.", .warning)
            }
        }
    }

    /// Reports a composition to Cockpit (docs/bridge.md § 12) once no job of it is running or waiting
    /// and none of its items not archived is still in the list (one the operator keeps there may be
    /// tried again: version 1 takes one report per composition). Per tape, what all its jobs sealed
    /// there; `failed`, what none archived. `fromComposition` is then cleared, if it is still that
    /// composition; the report is sent until Cockpit accepts it (`sendPendingReports`).
    func reportCompositionIfDone(_ id: String) {
        guard cockpit != nil else { return }
        let active = jobs.filter { $0.phase.isActive && $0.composition?.id == id }.count
        guard let report = ledger.reportIfDue(id, active: active, listed: Set(units.map(Self.unitKey))) else { return }
        if fromComposition?.id == id { fromComposition = nil }
        say("Cockpit: composition \(id) is over (\(report.tapes.map(\.tape).joined(separator: ", "))\(report.failed.isEmpty ? "" : "; \(report.failed.count) not archived: \(report.failed.joined(separator: ", "))")); reporting it")
        sendPendingReports()
    }

    /// Sends every report Cockpit has not accepted yet whose time has come; one that fails is sent
    /// again later (a minute, then twice as long each time, up to half an hour), after a restart too.
    func sendPendingReports() {
        guard let bridge = cockpit else { return }
        for p in ledger.due() where !sending.contains(p.id) {
            sending.insert(p.id)
            Task {
                do {
                    try await bridge.reportArchived(p.id, p.report)
                    ledger.sent(p.id)
                    say("Cockpit told: composition \(p.id) archived (\(p.report.tapes.map(\.tape).joined(separator: ", "))\(p.report.failed.isEmpty ? "" : "; \(p.report.failed.count) not archived"))\(p.attempts > 0 ? " after \(p.attempts + 1) tries" : "")")
                } catch {
                    // A refusal for good (400, 404, 409, 410, 422) is kept and shown, sent again only
                    // when asked; not authorised (401, 403) waits for the settings (or a launch).
                    let kind = CompositionLedger.Failure(error)
                    ledger.failed(p.id, kind == .permanent ? ((error as? CockpitBridge.Refusal)?.message ?? "\(error)") : "\(error)", as: kind)
                    if kind == .transient && p.attempts == 0 { say("Could not report composition \(p.id) to Cockpit (\(error)): it is sent again until Cockpit takes it.", .warning) }
                }
                sending.remove(p.id)
                objectWillChange.send()
                ensureReportTimer()
            }
        }
        ensureReportTimer()
    }

    /// Reports Cockpit refused (for good, or as not authorised): shown with « Send again ».
    var reportsHeldBack: [CompositionLedger.Pending] { ledger.refused + ledger.unauthorised }

    /// The operator sends a refused report again (TAPE › From Cockpit).
    func sendReportAgain(_ id: String) {
        guard ledger.sendAgain(id) else { return }
        objectWillChange.send()
        say("Composition \(id): sending the report to Cockpit again")
        sendPendingReports()
    }

    /// The Cockpit address or token changed (Settings): reports held back as not authorised go
    /// again at the next round (within 30 s, so a token being typed is not tried at each key).
    func cockpitSettingsChanged() {
        guard !ledger.unauthorised.isEmpty else { return }
        ledger.settingsChanged()
        objectWillChange.send()
        ensureReportTimer()
    }

    private func ensureReportTimer() {
        if ledger.toSend.isEmpty { reportTimer?.invalidate(); reportTimer = nil; return }
        guard reportTimer == nil else { return }
        reportTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendPendingReports() }
        }
    }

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
