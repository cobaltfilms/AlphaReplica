import Foundation
import ReplicaTape
import ReplicaCockpit

/// FIND & RESTORE with Cockpit consulted live (docs/bridge.md § 1c; Paul, 2026-12-16: "c'est Cockpit
/// la référence"). Cockpit's tapes are listed, searched and browsed in Cockpit itself; a restore asks
/// it for the files of what was ticked, with their hashes, when it is queued. The copy of its
/// catalogue imported before (§ 1b) leaves this Mac's catalogue: 19 million rows that made the
/// archive Mac slow and were stale as soon as a catalogue changed.
extension TapeModel {
    /// Cockpit, when an address is set (the self-test's stand-in otherwise).
    var liveSource: CockpitLive.Source? {
        if let liveSourceOverride { return liveSourceOverride }
        return cockpit.map { CockpitCatalogue.HTTP(baseURL: $0.baseURL, token: $0.token) }
    }

    /// A tape searched and browsed in Cockpit.
    func isLive(_ tape: String) -> Bool { cockpitLive && cockpitTapes.contains { $0.name == tape } }

    /// The tapes of this Mac's catalogue FIND & RESTORE lists: once Cockpit answers live, not the
    /// copy of its catalogue (it is being removed).
    var findTapes: [TapeCatalog.Tape] { cockpitLive ? tapes.filter { $0.origin != "cockpit" } : tapes }

    /// Lists Cockpit's tapes: at most once a minute, unless `force` (the Refresh button, a new address).
    func refreshCockpitLive(force: Bool = false) {
        guard let source = liveSource else {
            if cockpitLive || !cockpitTapes.isEmpty || cockpitLiveProblem != nil {
                cockpitLive = false; cockpitTapes = []; liveFolders = [:]; cockpitLiveProblem = nil
            }
            return
        }
        if cockpitLiveChecking && !force { return }
        if !force, let t = cockpitLiveChecked, Date().timeIntervalSince(t) < 60 { return }
        cockpitLiveChecking = true
        // Only the latest list counts (a new address, Refresh while one was under way).
        cockpitLiveGeneration += 1
        let generation = cockpitLiveGeneration
        Task {
            let answer: Result<([CockpitCatalogue.Volume], Bool), Error>
            do {
                let lto = try await source.volumes().filter { $0.kind == "lto" }
                answer = .success((lto, await CockpitLive.answersLive(source, volumes: lto)))
            } catch { answer = .failure(error) }
            guard generation == cockpitLiveGeneration else { return }
            cockpitLiveChecking = false
            cockpitLiveChecked = Date()
            switch answer {
            case .success(let (volumes, live)):
                cockpitLiveProblem = nil
                cockpitLive = live
                guard live else { cockpitVolumes = []; cockpitTapes = []; return }
                // A tape whose catalogue changed in Cockpit is listed again when opened.
                for v in volumes where cockpitFingerprints[v.name] != v.fingerprint {
                    liveFolders[v.name] = nil
                    cockpitFingerprints[v.name] = v.fingerprint
                }
                cockpitVolumes = volumes
                applyCockpitVolumes()
                let names = Set(cockpitTapes.map(\.name)).union(tapes.map(\.name))
                if let t = browseTape, !names.contains(t) { closeTape() }
                for t in restoreSelection.tapes where !names.contains(t) { restoreSelection.removeAll(onTape: t) }
                if let t = browseTape, isLive(t) { loadLiveFolder(t, browsePath) }
                removeCockpitCopy()
            case .failure(let e):
                // The tapes listed before stay: Cockpit may be back in a moment.
                cockpitLiveProblem = "Cockpit's tapes cannot be listed (\(Self.plain(e)))."
            }
        }
    }

    /// Cockpit's tapes as FIND & RESTORE lists them: those this Mac's catalogue records as its own
    /// (AlphaReplica wrote or read them) are left out, its record of them is searched.
    func applyCockpitVolumes() {
        let own = Set(tapes.filter { $0.origin != "cockpit" }.map(\.name))
        let now = cockpitVolumes.filter { !own.contains($0.name) }.map(CockpitLive.tape)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if now != cockpitTapes { cockpitTapes = now }
    }

    /// The tapes imported from Cockpit before it was consulted live leave this Mac's catalogue, in
    /// the background, on a connection of their own (searches and sessions go on meanwhile).
    func removeCockpitCopy() {
        guard cockpitLive, removingCockpitCopy == nil, let url = catalog?.url else { return }
        let copies = tapes.filter { $0.origin == "cockpit" }.map(\.name)
        guard !copies.isEmpty else { return }
        removingCockpitCopy = (0, copies.count)
        // The index stops reading them and drops them now.
        if let running = indexStop { running.set(); indexAgain = true } else { refreshSearchIndex() }
        say("Cockpit is consulted live: the copy of its catalogue imported before (\(copies.count) tape\(copies.count == 1 ? "" : "s")) leaves this Mac's catalogue.")
        Task.detached(priority: .utility) {
            var problem: String?
            do {
                let cat = try TapeCatalog(url: url)
                for (i, t) in copies.enumerated() {
                    try cat.removeTape(t)
                    await MainActor.run { self.removingCockpitCopy = (i + 1, copies.count) }
                }
            } catch { problem = "\(error)" }
            let failed = problem
            await MainActor.run {
                self.removingCockpitCopy = nil
                if let failed { self.say("The copy of Cockpit's catalogue could not be removed (\(failed)); it is tried again at the next launch.", .warning) }
                self.reloadTapes()
            }
        }
    }

    /// What one folder of a Cockpit tape holds, asked once (then kept until its catalogue changes).
    func loadLiveFolder(_ tape: String, _ path: String) {
        let key = tape + "\u{1}" + path
        guard liveFolders[tape]?[path] == nil, !liveFoldersAsked.contains(key), let source = liveSource else { return }
        liveFoldersAsked.insert(key)
        liveFolderProblems[key] = nil
        Task {
            do {
                let listing = try await source.folder(volume: tape, path: path)
                liveFolders[tape, default: [:]][path] = listing
                let (folders, files) = CockpitLive.rows(of: listing, tape: tape)
                for f in folders { itemTotals[.init(tape: tape, path: f.path, isFolder: true)] = (f.bytes, f.files) }
                for (f, e) in zip(files, listing.entries.filter { !$0.folder }) {
                    itemTotals[.init(tape: tape, path: f.path, isFolder: false)] = (f.size, e.files)
                }
            } catch {
                liveFolderProblems[key] = "Cockpit did not list \(path.isEmpty ? tape : path) (\(Self.plain(error)))."
            }
            liveFoldersAsked.remove(key)
        }
    }

    /// The folders and files of a Cockpit tape's folder, when Cockpit has listed it.
    func liveListing(_ tape: String, _ path: String) -> (folders: [TapeTree.Folder], files: [TapeCatalog.FileRow])? {
        liveFolders[tape]?[path].map { CockpitLive.rows(of: $0, tape: tape) }
    }

    /// The size and file count of an item on a Cockpit tape, from what Cockpit listed (nil: not yet).
    func liveTotals(_ item: RestoreSelection.Item) -> TotalPair? {
        if item.isFolder && item.path.isEmpty {
            return cockpitTapes.first { $0.name == item.tape }.map { ($0.used, $0.fileCount) }
        }
        let parent = (item.path as NSString).deletingLastPathComponent, name = (item.path as NSString).lastPathComponent
        guard let e = liveFolders[item.tape]?[parent]?.entries.first(where: { $0.name == name && $0.folder == item.isFolder }) else { return nil }
        return (e.bytes ?? 0, e.files)
    }

    /// Folders a search found in Cockpit carry no size: the folders above them are listed (a few
    /// dozen at most), which gives it.
    func fillLiveFolderTotals(_ hits: [TapeSearch.FolderHit]) {
        var asked = Set<String>()
        for h in hits where isLive(h.tape) && itemTotals[.init(tape: h.tape, path: h.path, isFolder: true)] == nil {
            let parent = (h.path as NSString).deletingLastPathComponent
            guard asked.insert(h.tape + "\u{1}" + parent).inserted else { continue }
            if asked.count > 40 { break }
            loadLiveFolder(h.tape, parent)
        }
    }

    /// A network error as people read it ("The request timed out."), not NSURLErrorDomain's dump.
    nonisolated static func plain(_ error: Error) -> String {
        if let u = error as? URLError { return u.localizedDescription.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        return "\(error)"
    }

    struct LiveSearchPlan: Sendable {
        var source: CockpitLive.Source
        var names: Set<String>
        /// The tape opened is one of Cockpit's: this Mac's catalogue is not searched.
        var onlyCockpit: Bool
    }

    struct LiveFound: Sendable {
        var hits = TapeSearch.Hits()
        var totals: [RestoreSelection.Item: TotalPair] = [:]
        var more = false
        var tooShort = false
        var problem: String?
    }

    func liveSearchPlan(tape: String?) -> LiveSearchPlan? {
        guard cockpitLive, !cockpitTapes.isEmpty, let source = liveSource else { return nil }
        if let tape, !isLive(tape) { return nil }
        return LiveSearchPlan(source: source, names: Set(cockpitTapes.map(\.name)), onlyCockpit: tape != nil)
    }

    /// Names holding `query` on Cockpit's tapes (on `tape` only when one is open).
    nonisolated static func searchCockpit(_ plan: LiveSearchPlan?, query: String, tape: String?) async -> LiveFound? {
        guard let plan else { return nil }
        var f = LiveFound()
        let q = String(query.trimmingCharacters(in: .whitespaces).prefix(CockpitLive.maximumQuery))
        guard q.count >= CockpitLive.minimumQuery else { f.tooShort = true; return f }
        do {
            let answer = try await plan.source.search(q, volume: tape, limit: liveSearchLimit)
            f.more = answer.more
            for h in answer.hits where plan.names.contains(h.volume) {
                let path = TapeTree.clean(h.path)
                guard !path.isEmpty else { continue }
                if h.folder {
                    f.hits.folders.append(.init(tape: h.volume, path: path))
                } else {
                    f.hits.files.append(TapeCatalog.FileRow(tape: h.volume, path: path, size: h.size ?? 0, modified: nil, xxh64: nil, xxh128: nil))
                    f.totals[.init(tape: h.volume, path: path, isFolder: false)] = (h.size ?? 0, h.images ?? 1)
                }
            }
        } catch is CancellationError {
        } catch {
            f.problem = "Cockpit's tapes were not searched (\(plain(error)))."
        }
        return f
    }

    nonisolated static let liveSearchLimit = 1_000

    nonisolated static func merge(_ live: LiveFound?, into found: inout Found) {
        guard let live else { return }
        if live.tooShort { found.tooShort = true }
        found.hits.folders += live.hits.folders
        found.hits.files += live.hits.files
        for (k, v) in live.totals { found.totals[k] = v }
        found.cockpitMore = live.more
        found.cockpitProblem = live.problem
    }

    /// A restore from a Cockpit tape: Cockpit gives the files of what was ticked (and their hashes)
    /// now; the restore reads them and checks each against what Cockpit gave.
    func queueLiveRestore(_ tape: String, items: [RestoreSelection.Item], to destination: URL) {
        guard let source = liveSource else { say("Restore from \(tape): no Cockpit address any more. Nothing was done for it.", .error); return }
        // The tape in the drive is named without the "(ltfs)" Cockpit's name may carry.
        let label = CockpitLive.ltfsName(tape)
        say("Restore from \(tape): asking Cockpit for the files of what is ticked…" + (label != tape ? " The tape is read as \(label)." : ""))
        liveRestoresPreparing += 1
        Task {
            defer { liveRestoresPreparing -= 1 }
            do {
                // Read and sorted away from the main thread: a whole tape is a million rows.
                let plan = try await Task.detached(priority: .userInitiated) {
                    var parts: [(item: RestoreSelection.Item, rows: [TapeCatalog.FileRow])] = []
                    for i in items {
                        let lines = try await CockpitLive.files(from: source, volume: tape, under: i.path)
                        parts.append((i, CockpitLive.rows(lines, tape: label)))
                    }
                    return CockpitLive.restorePlan(parts)
                }.value
                guard !plan.paths.isEmpty, !plan.files.isEmpty else {
                    say("Restore from \(tape): Cockpit lists none of what was ticked any more.", .warning); return
                }
                queueRestore(tape: label, paths: plan.paths, files: plan.files, expected: plan.files, to: destination)
            } catch {
                say("Restore from \(tape): Cockpit did not give the files to restore (\(Self.plain(error))). Nothing was done for it.", .error)
            }
        }
    }
}
