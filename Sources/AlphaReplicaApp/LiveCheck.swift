import Foundation
import ReplicaTape
import ReplicaCockpit

/// `AlphaReplica --live-check`: FIND & RESTORE against the Cockpit set in Settings and the real
/// catalogue, without a window (docs/bridge.md § 1c). It lists Cockpit's tapes, lets the copy of
/// its catalogue imported before leave the catalogue, browses, searches, ticks and plans a
/// restore, then checks what an unreachable Cockpit looks like, timing each step and the longest
/// moment the main thread was held. Nothing is persisted in the settings; no tape drive is looked
/// at, and no tape is read: run it with HOME and CFFIXED_USER_HOME on a copy of the catalogue,
/// since the copy of Cockpit's catalogue leaves it for good.
@MainActor
enum LiveCheck {
    /// Records the longest gap between two beats of a 50 ms timer on the main thread.
    @MainActor final class Beat {
        var last = Date(), longest = 0.0
        func tick() { let n = Date(); longest = max(longest, n.timeIntervalSince(last)); last = n }
        func take() -> Double { defer { longest = 0; last = Date() }; return longest }
    }

    static func run() -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ what: String) { print(ok ? "  ✓ \(what)" : "  ✗ \(what)"); if !ok { failures += 1 } }
        func note(_ what: String) { print("    \(what)") }
        let beat = Beat()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in MainActor.assumeIsolated { beat.tick() } }
        func step(_ what: String) { print("\n• \(what)"); _ = beat.take() }
        func held() { note(String(format: "main thread held at most %.2f s", beat.take())) }
        func wait(_ seconds: TimeInterval, _ done: () -> Bool) -> Double {
            let start = Date(), deadline = start.addingTimeInterval(seconds)
            while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            return Date().timeIntervalSince(start)
        }
        func secs(_ d: Double) -> String { String(format: "%.2f s", d) }

        let s = AppSettings.load()
        guard !s.tape.cockpitURL.isEmpty else { print("No Cockpit address in Settings › Tape."); return 2 }
        print("Cockpit: \(s.tape.cockpitURL)   catalogue: \(TapeCatalog.defaultURL.path)")
        let m = OffloadModel(settings: s, persist: false, journal: nil)
        // Whether the bridge token was read from the keychain (never printed).
        print("Bridge token: \((Keychain.get("cockpit-token") ?? "").isEmpty ? "NOT readable from the keychain" : "read from the keychain")")

        // 1. Opening.
        step("Opening the catalogue")
        let t = TapeModel(app: m)
        let opened = wait(600) { t.catalog != nil && t.catalogueStatus == nil }
        check(t.catalog != nil, "catalogue open in \(secs(opened))")
        let byOrigin = Dictionary(grouping: t.tapes, by: { $0.origin ?? "?" }).mapValues(\.count)
        note("tapes by origin: \(byOrigin.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
        held()

        // 2. Cockpit's tapes, live.
        step("Listing Cockpit's tapes")
        t.refreshCockpitLive(force: true)
        let listed = wait(120) { t.cockpitLive || t.cockpitLiveProblem != nil }
        check(t.cockpitLive && t.cockpitLiveProblem == nil, "Cockpit answers live in \(secs(listed))" + (t.cockpitLiveProblem.map { ": \($0)" } ?? ""))
        guard t.cockpitLive else { timer.invalidate(); return 1 }
        let names = t.cockpitTapes.map(\.name)
        let ltfs = names.filter { CockpitLive.ltfsName($0) != $0 }
        note("\(names.count) Cockpit tapes, \(ltfs.count) read under another name: "
             + ltfs.prefix(3).map { "\"\($0)\" → \"\(CockpitLive.ltfsName($0))\"" }.joined(separator: ", "))
        let odd = names.map(CockpitLive.ltfsName).filter { $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) == nil }
        note("names with other characters (\(odd.count)): \(odd.map { "\"\($0)\"" }.joined(separator: ", "))")
        held()

        // 3. The copy of Cockpit's catalogue leaves.
        step("Removing the copy of Cockpit's catalogue")
        var lastShown = Date()
        let removed = wait(3600) {
            if Date().timeIntervalSince(lastShown) > 15, let r = t.removingCockpitCopy { note("\(r.done) of \(r.total)"); lastShown = Date() }
            return t.removingCockpitCopy == nil && !t.tapes.contains { $0.origin == "cockpit" }
        }
        check(!t.tapes.contains { $0.origin == "cockpit" }, "copy removed in \(secs(removed)); this Mac's catalogue: \(t.findTapes.count) tapes")
        check(!t.log.contains { $0.text.contains("could not be removed") }, "no problem removing it")
        held()

        // 4. Browsing three tapes, three levels down.
        step("Browsing")
        var seen: [String] = []   // names met, for the accent search
        var someFolder: RestoreSelection.Item?, someFile: RestoreSelection.Item?, someSequence: RestoreSelection.Item?
        let picks = names.isEmpty ? [] : Array(Set([names[0], names[names.count / 2], names[names.count - 1]])).sorted()
        for tape in picks {
            t.openTape(tape)
            var path = "", level = 0
            while level < 4 {
                let took = wait(60) { t.liveListing(tape, path) != nil || t.liveFolderProblems[tape + "\u{1}" + path] != nil }
                guard let raw = t.liveFolders[tape]?[path] else {
                    check(false, "\(tape) /\(path): \(t.liveFolderProblems[tape + "\u{1}" + path] ?? "no answer")"); break
                }
                let folders = raw.entries.filter(\.folder), files = raw.entries.filter { !$0.folder }
                let sum = raw.entries.reduce(0) { $0 + $1.files }
                let expected = level == 0 ? t.cockpitVolumes.first { $0.name == tape }?.files : t.liveFolders[tape]?[(path as NSString).deletingLastPathComponent]?
                    .entries.first { $0.folder && $0.name == (path as NSString).lastPathComponent }?.files
                let sequences = files.filter { $0.name.contains("[#") }
                note("\(tape) /\(path.isEmpty ? "" : "…/" + (path as NSString).lastPathComponent): \(folders.count) folders, \(files.count) files"
                     + (sequences.isEmpty ? "" : " (\(sequences.count) sequences)") + " in \(secs(took)); files below \(sum)"
                     + (expected.map { $0 == sum ? " = the parent's count" : " ≠ the parent's count \($0)" } ?? ""))
                if let e = expected, e != sum { check(false, "\(tape) /\(path): the file counts disagree") }
                seen += raw.entries.map(\.name)
                if let f = files.first, someFile == nil, !f.name.contains("[#") {
                    someFile = .init(tape: tape, path: path.isEmpty ? f.name : path + "/" + f.name, isFolder: false)
                }
                if let q = sequences.first, someSequence == nil {
                    someSequence = .init(tape: tape, path: path.isEmpty ? q.name : path + "/" + q.name, isFolder: false)
                }
                guard let next = folders.max(by: { $0.files < $1.files }) else { break }
                path = path.isEmpty ? next.name : path + "/" + next.name
                if level == 1, someFolder == nil { someFolder = .init(tape: tape, path: path, isFolder: true) }
                t.loadLiveFolder(tape, path)
                level += 1
            }
            t.closeTape()
        }
        held()

        // 5. Searching.
        step("Searching")
        func search(_ q: String, in tape: String? = nil) -> (took: Double, hits: TapeSearch.Hits) {
            if let tape { t.openTape(tape) } else { t.closeTape() }
            t.query = q
            t.searchSoon(delay: 0)
            let took = wait(120) { !t.searching }
            return (took, t.searchHits)
        }
        let words = picks.compactMap { t.liveFolders[$0]?[""]?.entries.first(where: \.folder)?.name }
        for w in words.prefix(3) {
            let q = String(w.prefix(12))
            let r = search(q)
            let onCockpit = r.hits.folders.filter { t.isLive($0.tape) }.count + r.hits.files.filter { t.isLive($0.tape) }.count
            check(onCockpit > 0 && t.cockpitSearchProblem == nil,
                  "\"\(q)\": \(r.hits.folders.count) folders, \(r.hits.files.count) files (\(onCockpit) on Cockpit's tapes) in \(secs(r.took))"
                  + (t.cockpitSearchMore ? ", Cockpit has more" : "") + (t.cockpitSearchProblem.map { ": \($0)" } ?? ""))
            let folders = r.hits.folders.prefix(40).map { RestoreSelection.Item(tape: $0.tape, path: $0.path, isFolder: true) }
            let sized = wait(60) { folders.allSatisfy { t.itemTotals[$0] != nil } }
            note("sizes of its first \(folders.count) folders in \(secs(sized))")
        }
        let short = search("ab")
        // This Mac's catalogue is small now: it is still searched; Cockpit is asked from 3 characters.
        check(t.searchTooShort && !short.hits.folders.contains { t.isLive($0.tape) } && !short.hits.files.contains { t.isLive($0.tape) },
              "2 characters: Cockpit not asked, \"Type at least 3 characters\" shown (\(short.hits.folders.count + short.hits.files.count) hits on this Mac's tapes)")
        if let accented = seen.first(where: { $0.unicodeScalars.contains { "éèàçùêëïô".unicodeScalars.contains($0) } }),
           let r = accented.range(of: "[éèàçùêëïô]", options: .regularExpression) {
            let from = accented.index(r.lowerBound, offsetBy: -2, limitedBy: accented.startIndex) ?? accented.startIndex
            let to = accented.index(r.upperBound, offsetBy: 2, limitedBy: accented.endIndex) ?? accented.endIndex
            let q = String(accented[from..<to])
            let composed = search(q.precomposedStringWithCanonicalMapping), decomposed = search(q.decomposedStringWithCanonicalMapping)
            let a = composed.hits.folders.count + composed.hits.files.count, b = decomposed.hits.folders.count + decomposed.hits.files.count
            check(a > 0 && a == b, "accented \"\(q)\": \(a) hits typed composed, \(b) decomposed")
        } else {
            // None met while browsing: words French names often hold.
            var tried = false
            for q in ["ément", "ées", "été", "séq", "Génér"] {
                let composed = search(q.precomposedStringWithCanonicalMapping)
                let a = composed.hits.folders.count + composed.hits.files.count
                guard a > 0 else { continue }
                let decomposed = search(q.decomposedStringWithCanonicalMapping)
                let b = decomposed.hits.folders.count + decomposed.hits.files.count
                check(a == b, "accented \"\(q)\": \(a) hits typed composed, \(b) decomposed, in \(secs(composed.took))")
                tried = true; break
            }
            if !tried { note("no accented name found") }
        }
        if let tape = picks.first, let w = t.liveFolders[tape]?[""]?.entries.first(where: \.folder)?.name {
            let r = search(String(w.prefix(12)), in: tape)
            let elsewhere = r.hits.folders.filter { $0.tape != tape }.count + r.hits.files.filter { $0.tape != tape }.count
            check(r.hits.folders.count + r.hits.files.count > 0 && elsewhere == 0,
                  "inside \(tape): \(r.hits.folders.count) folders, \(r.hits.files.count) files, none elsewhere, in \(secs(r.took))")
        }
        t.query = ""; t.closeTape()
        held()

        // 6. Ticking.
        step("Ticking")
        for item in [someFolder, someFile, someSequence].compactMap({ $0 }) {
            t.toggle(item)
            _ = wait(30) { t.itemTotals[item] != nil }
            let tot = t.totals(of: item)
            check(tot.files > 0, "\(item.isFolder ? "folder" : item.path.contains("[#") ? "sequence" : "file") …/\((item.path as NSString).lastPathComponent): "
                  + "\(tot.files) files, \(ByteCountFormatter.string(fromByteCount: Int64(tot.bytes), countStyle: .file))")
        }
        let sum = t.selectionSummary
        note("ticked: \(sum.files) files, \(ByteCountFormatter.string(fromByteCount: Int64(sum.bytes), countStyle: .file)) on \(sum.tapes.count) tapes")
        held()

        // 7. What a restore would ask for (no tape is read).
        step("Planning a restore")
        // LIVE_CHECK_ALSO="TAPE|folder": one more folder to plan (a tape whose catalogue has hashes).
        var items = Array(t.restoreSelection.items)
        if let also = ProcessInfo.processInfo.environment["LIVE_CHECK_ALSO"], let bar = also.firstIndex(of: "|") {
            let label = String(also[..<bar]), path = String(also[also.index(after: bar)...])
            if let name = names.first(where: { CockpitLive.ltfsName($0) == label }) { items.append(.init(tape: name, path: path, isFolder: true)) }
            else { check(false, "\(label): not among Cockpit's tapes") }
        }
        if let source = t.liveSource {
            for item in items {
                let label = CockpitLive.ltfsName(item.tape)
                let started = Date()
                let box = Box()
                // As queueLiveRestore does it: asked and built away from the main thread.
                Task.detached {
                    do {
                        let rows = CockpitLive.rows(try await CockpitLive.files(from: source, volume: item.tape, under: item.path), tape: label)
                        let plan = CockpitLive.restorePlan([(item, rows)])
                        box.result = .success((plan.files.count, rows.filter { $0.xxh64 != nil || $0.xxh128 != nil }.count,
                                               !plan.files.isEmpty && plan.files.allSatisfy { $0.tape == label }))
                    } catch { box.result = .failure(error) }
                }
                _ = wait(300) { box.result != nil }
                switch box.result {
                case .success(let (files, hashed, named)):
                    check(files > 0 && named,
                          "\(item.tape) → read as \(label): \(files) files to restore, \(hashed) with a hash, asked in \(secs(Date().timeIntervalSince(started)))")
                case .failure(let e): check(false, "\(item.tape): \(e)")
                case nil: check(false, "\(item.tape): no answer")
                }
            }
        }
        t.restoreSelection = RestoreSelection()
        held()

        // 8. Cockpit unreachable.
        step("Cockpit unreachable")
        t.liveSourceOverride = CockpitCatalogue.HTTP(baseURL: URL(string: "http://127.0.0.1:9/")!, token: nil)
        t.cockpitLiveProblem = nil
        t.refreshCockpitLive(force: true)
        _ = wait(60) { t.cockpitLiveProblem != nil }
        check(t.cockpitLiveProblem != nil, "tape list: \(t.cockpitLiveProblem ?? "no message")")
        note("Cockpit's tapes still listed: \(t.cockpitTapes.count)")
        if let mine = t.findTapes.first, let row = try? t.catalog?.files(onTape: mine.name).first {
            let word = String(((row.path as NSString).lastPathComponent as NSString).deletingPathExtension.prefix(12))
            let r = search(word)
            check(r.hits.folders.contains { $0.tape == mine.name } || r.hits.files.contains { $0.tape == mine.name },
                  "this Mac's tapes still searched (\(r.hits.folders.count + r.hits.files.count) hits for \"\(word)\")")
            check(t.cockpitSearchProblem != nil, "search: \(t.cockpitSearchProblem ?? "no message")")
        }
        held()

        timer.invalidate()
        print("\n\(failures == 0 ? "All checks passed" : "\(failures) check(s) failed").")
        return failures == 0 ? 0 : 1
    }

    final class Box: @unchecked Sendable { var result: Result<(Int, Int, Bool), Error>? }
}
