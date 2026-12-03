import Foundation
import ReplicaKit

/// A project as its `.arproj` file holds it: the project itself, flat, as the `Projects/<id>.json` files of
/// 0.2.x held it, and a copy of the destinations it uses. AlphaReplica works from `destinations.json`;
/// the copy is read only when the file is opened on a Mac that does not know those destinations.
/// Never a password: an SMB address keeps server and share, and cloud credentials stay in the accounts file.
struct ProjectFile: Codable, Equatable {
    static let fileExtension = "arproj"
    /// Declared by the app bundle (scripts/make-app.sh): Finder shows the files as AlphaReplica projects.
    static let typeIdentifier = "be.cobaltfilms.alphareplica.project"
    /// A project file is a few kilobytes; anything far bigger is not one.
    static let maximumSize = 4 << 20

    var project: Project
    var destinations: [DestinationConfig]

    private enum Keys: String, CodingKey { case app, version, destinations }

    init(project: Project, destinations: [DestinationConfig]) {
        self.project = project
        self.destinations = destinations.map { d in
            var d = d
            if let r = d.remoteURL {
                let parts = SMBAddress.split(r)
                d.remoteURL = parts.url
                if d.remoteUser?.isEmpty ?? true { d.remoteUser = parts.user }
            }
            return d
        }
    }

    init(from d: Decoder) throws {
        project = try Project(from: d)
        let c = try d.container(keyedBy: Keys.self)
        destinations = (try? c.decodeIfPresent([DestinationConfig].self, forKey: .destinations)) ?? []
    }

    func encode(to e: Encoder) throws {
        try project.encode(to: e)
        var c = e.container(keyedBy: Keys.self)
        try c.encode("AlphaReplica", forKey: .app)
        try c.encode(1, forKey: .version)
        try c.encode(destinations, forKey: .destinations)
    }

    /// The project in `url`, or nil. Only a file with a project's id and details counts as one: any JSON
    /// object would otherwise decode as a project made of defaults. Nothing is moved or changed.
    static func read(_ url: URL) -> ProjectFile? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maximumSize,
              let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = object["id"] as? String, UUID(uuidString: id) != nil, object["info"] is [String: Any] else { return nil }
        return try? JSONDecoder().decode(ProjectFile.self, from: data)
    }
}

/// The project files in `Projects/`: one `<name>.arproj` per project, named after it and renamed with it
/// ("HARBOUR.arproj"; "HARBOUR 2.arproj" when another project already has the name). The id inside the
/// file, not its name, says which project it is.
enum ProjectStore {
    /// The file name a project called `name` gets: characters a file name cannot hold become "-",
    /// never hidden, never empty, never endless.
    static func baseName(for name: String) -> String {
        var s = String(String.UnicodeScalarView(name.unicodeScalars.compactMap { c -> Unicode.Scalar? in
            if c == "/" || c == ":" { return "-" }
            return CharacterSet.controlCharacters.contains(c) ? nil : c
        }))
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        if s.count > 80 { s = String(s.prefix(80)) }
        s = s.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? "Project" : s
    }

    static func files(in dir: URL) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return all.filter { $0.pathExtension.lowercased() == ProjectFile.fileExtension }
    }

    /// The file holding project `id`, if any (its usual name is looked at first, then every file).
    static func file(for id: UUID, named name: String? = nil, in dir: URL) -> URL? {
        struct Head: Decodable { let id: UUID }
        func holds(_ u: URL) -> Bool {
            (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(Head.self, from: $0) }?.id == id
        }
        if let name {
            let usual = dir.appendingPathComponent(baseName(for: name)).appendingPathExtension(ProjectFile.fileExtension)
            if holds(usual) { return usual }
        }
        return files(in: dir).first(where: holds)
    }

    /// Whether a file named `stem` suits a project whose name gives `base`: "HARBOUR", or "HARBOUR 2" beside
    /// another HARBOUR. Case is ignored, as the Mac's disk ignores it.
    static func fits(_ stem: String, _ base: String) -> Bool {
        if stem.caseInsensitiveCompare(base) == .orderedSame { return true }
        guard stem.count > base.count + 1, stem.lowercased().hasPrefix(base.lowercased() + " ") else { return false }
        return stem.dropFirst(base.count + 1).allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Where `p` is written: the file it has when its name still fits, else the first free name from it.
    static func target(for p: Project, current: URL?, in dir: URL) -> URL {
        let base = baseName(for: p.info.name)
        if let current, fits(current.deletingPathExtension().lastPathComponent, base) { return current }
        for n in 1... {
            let u = dir.appendingPathComponent(n == 1 ? base : "\(base) \(n)").appendingPathExtension(ProjectFile.fileExtension)
            if !FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return dir   // not reached
    }

    /// Writes `p` with a copy of `destinations` (the ones it uses). A project whose name changed has its
    /// file renamed first; if the rename fails, it is written under its old name. Nothing is ever deleted.
    /// Returns the file, or nil when it could not be written.
    @discardableResult
    static func save(_ p: Project, destinations: [DestinationConfig], in dir: URL) -> URL? {
        let current = file(for: p.id, named: p.info.name, in: dir)
        var url = target(for: p, current: current, in: dir)
        if let current, url != current {
            do { try FileManager.default.moveItem(at: current, to: url) } catch { url = current }
        }
        return AppSettings.write(ProjectFile(project: p, destinations: destinations), to: url) ? url : nil
    }

    /// Every project in `dir`, the most recently changed first; one entry per project, files that cannot
    /// be read left alone.
    static func list(in dir: URL) -> [ProjectSummary] {
        let all = files(in: dir).compactMap { u -> ProjectSummary? in
            guard let f = ProjectFile.read(u) else { return nil }
            let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return ProjectSummary(id: f.project.id, name: f.project.info.name, shootDay: f.project.info.shootDay, modified: m, file: u)
        }
        .sorted { $0.modified > $1.modified }
        var seen = Set<UUID>()
        return all.filter { seen.insert($0.id).inserted }
    }

    /// Projects 0.2.x saved as `Projects/<id>.json` become `<name>.arproj`: the same content, with a copy
    /// of the destinations they use. The .json goes only once its .arproj is written; a file that cannot
    /// be read, or a project that already has an .arproj, is left as it is.
    static func migrateJSON(in dir: URL, destinations: [DestinationConfig]) {
        let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for u in all where u.pathExtension == "json" && UUID(uuidString: u.deletingPathExtension().lastPathComponent) != nil {
            guard let data = try? Data(contentsOf: u), let p = try? JSONDecoder().decode(Project.self, from: data),
                  file(for: p.id, named: p.info.name, in: dir) == nil else { continue }
            if save(p, destinations: destinations.filter { p.destinationIDs.contains($0.id) }, in: dir) != nil {
                try? FileManager.default.removeItem(at: u)
            }
        }
    }
}

/// A project file from elsewhere for a project this Mac already has, saved differently.
struct ProjectImport: Identifiable {
    let id = UUID()
    let file: ProjectFile
    let fileName: String
    /// The name of this Mac's copy of the project.
    let existingName: String
}
