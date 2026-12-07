// The "all release notes" list of AlphaShared (Sources/AlphaSub/UI/Updater.swift, fetchAllReleaseNotes and its appcast
// merge), as pure functions so the choice of versions can be tested; plus what the update window shows: every version
// since the running one, for a user who skipped some.
import Foundation

/// One published version's notes.
public struct ReleaseNote: Identifiable, Equatable, Sendable {
    /// The release tag (`v0.2.1`), or `v<version>` for a version only an appcast names.
    public let id: String
    public let version: String
    public let title: String
    /// Markdown.
    public let body: String
    /// `yyyy-MM-dd`, or empty (an appcast carries no date).
    public let date: String
    public let prerelease: Bool

    public init(id: String, version: String, title: String, body: String, date: String, prerelease: Bool) {
        self.id = id; self.version = version; self.title = title; self.body = body; self.date = date; self.prerelease = prerelease
    }
}

/// What a load of the notes gave.
public struct ReleaseNotesLoad: Equatable, Sendable {
    /// Newest first.
    public var notes: [ReleaseNote]
    /// Did GitHub's releases answer? False: only what the appcasts say (offline, rate-limited).
    public var fromGitHub: Bool

    public init(notes: [ReleaseNote], fromGitHub: Bool) { self.notes = notes; self.fromGitHub = fromGitHub }
}

public enum ReleaseNotesCatalog {

    /// A version with anything after its numbers (`0.3.0b1`) is a beta.
    public static func isPrerelease(version: String) -> Bool {
        !version.isEmpty && !version.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }

    /// Every version to list, newest first, one entry per version: the product's releases on GitHub
    /// (betas only for someone on the beta channel, or the one running), and a version an appcast
    /// already offers but GitHub does not list yet. `appcasts` are the channels' latest entries.
    public static func all(releases: [UpdateFeed.Release], appcasts: [(info: UpdateInfo, beta: Bool)],
                           product: String, includeBetas: Bool, running: String) -> [ReleaseNote] {
        var notes: [ReleaseNote] = []
        var index: [String: Int] = [:]
        for r in releases {
            let beta = r.prerelease || isPrerelease(version: r.version)
            guard !beta || includeBetas || r.version == running, index[r.version] == nil else { continue }
            index[r.version] = notes.count
            notes.append(ReleaseNote(id: r.tag, version: r.version, title: r.title, body: r.notes, date: r.date, prerelease: beta))
        }
        for (info, beta) in appcasts {
            let isBeta = beta || isPrerelease(version: info.version)
            guard !isBeta || includeBetas || info.version == running else { continue }
            merge(info, beta: isBeta, product: product, into: &notes, index: &index)
        }
        return newestFirst(notes)
    }

    /// What the update window shows for `offered`: the notes of every version newer than `running` up to
    /// the offered one (betas in between only on the beta channel), newest first. The offered version is
    /// always there, with the appcast's notes when GitHub has none for it — which is all there is when
    /// GitHub could not be reached (`notes` empty), or when a channel switch offers an older build.
    public static func since(running: String, offered: UpdateInfo, from notes: [ReleaseNote],
                             includeBetas: Bool, product: String) -> [ReleaseNote] {
        var picked: [ReleaseNote] = []
        var index: [String: Int] = [:]
        for n in notes where index[n.version] == nil
            && VersionComparator.isNewer(n.version, than: running)
            && !VersionComparator.isNewer(n.version, than: offered.version)
            && (includeBetas || !n.prerelease || n.version == offered.version) {
            index[n.version] = picked.count
            picked.append(n)
        }
        // The offered build itself even when it is not newer (a channel switch), with GitHub's notes if it has them.
        if index[offered.version] == nil, let n = notes.first(where: { $0.version == offered.version }) {
            index[n.version] = picked.count
            picked.append(n)
        }
        merge(offered, beta: isPrerelease(version: offered.version), product: product, into: &picked, index: &index)
        return newestFirst(picked)
    }

    /// Add an appcast's entry, or give its notes to the release that has none.
    private static func merge(_ info: UpdateInfo, beta: Bool, product: String,
                              into notes: inout [ReleaseNote], index: inout [String: Int]) {
        let body = (info.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = index[info.version] {
            let n = notes[i]
            if n.body.isEmpty, !body.isEmpty {
                notes[i] = ReleaseNote(id: n.id, version: n.version, title: n.title, body: body, date: n.date, prerelease: n.prerelease)
            }
            return
        }
        index[info.version] = notes.count
        notes.append(ReleaseNote(id: "v\(info.version)", version: info.version, title: "\(product) \(info.version)",
                                 body: body, date: "", prerelease: beta))
    }

    /// By version, not by date: an appcast entry has none.
    private static func newestFirst(_ notes: [ReleaseNote]) -> [ReleaseNote] {
        notes.enumerated().sorted { a, b in
            if VersionComparator.isNewer(a.element.version, than: b.element.version) { return true }
            if VersionComparator.isNewer(b.element.version, than: a.element.version) { return false }
            return a.offset < b.offset
        }.map(\.element)
    }
}
