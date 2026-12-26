import Foundation
import SwiftUI
import ReplicaKit
import ReplicaCloud
import ReplicaUpdate
import ReplicaSync

struct SyncFilterTemplate: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var filter: SyncFilter
}

/// Automatic updates (github.com/cobaltfilms/AlphaReplica, read anonymously).
struct UpdateSettings: Codable, Equatable {
    var automatic = true
    var channel: UpdateChannel = .stable

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        automatic = (try? c.decodeIfPresent(Bool.self, forKey: .automatic)) ?? true
        channel = (try? c.decodeIfPresent(UpdateChannel.self, forKey: .channel)) ?? .stable
    }
}

enum DestinationKind: String, Codable, CaseIterable, Identifiable {
    case raid, nas, shuttle, cloud
    var id: String { rawValue }
    var title: String { switch self { case .raid: "RAID / drive"; case .nas: "NAS / SMB share"; case .shuttle: "Shuttle drive"; case .cloud: "Cloud / server" } }
    var short: String { switch self { case .raid: "RAID"; case .nas: "NAS"; case .shuttle: "SHUTTLE"; case .cloud: "CLOUD" } }
    var color: Color { switch self { case .raid: Theme.raid; case .nas: Theme.nas; case .shuttle: Theme.shuttle; case .cloud: Theme.cloud } }
    /// What a folder on a mounted volume can be (a cloud destination is one from the start and stays one).
    static let local: [DestinationKind] = [.raid, .nas, .shuttle]
}

/// A folder in a cloud or on a server, reached through rclone: an account of AlphaReplica's
/// cloud accounts and a folder on it. Credentials are in the (encrypted) accounts file, never here.
struct CloudDestination: Codable, Equatable {
    var remote: String
    var path: String
    var verification: CloudVerification = .readBack
    /// Files sent and read back at the same time.
    var transfers = 4
    /// rclone `--bwlimit`: "20M", "08:00,5M 19:00,off"… Empty: no limit.
    var bandwidthLimit = ""

    init(remote: String, path: String, verification: CloudVerification = .readBack, transfers: Int = 4, bandwidthLimit: String = "") {
        self.remote = remote; self.path = path; self.verification = verification; self.transfers = transfers; self.bandwidthLimit = bandwidthLimit
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        remote = try c.decodeIfPresent(String.self, forKey: .remote) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        verification = (try? c.decodeIfPresent(CloudVerification.self, forKey: .verification)) ?? .readBack
        transfers = (try? c.decodeIfPresent(Int.self, forKey: .transfers)) ?? 4
        bandwidthLimit = (try? c.decodeIfPresent(String.self, forKey: .bandwidthLimit)) ?? ""
    }

    var target: CloudTarget { CloudTarget(remote: remote, path: path) }
}

/// A destination the operator chose: a folder (often a volume root) and what it is.
struct DestinationConfig: Codable, Identifiable, Equatable {
    var id = UUID()
    var path: String
    var name: String
    var kind: DestinationKind
    /// New sources are linked to it automatically.
    var receivesEveryCard = true
    /// For a share AlphaReplica mounted itself: `smb://server/share`, so it can mount it again.
    /// Never holds a password (it goes to the keychain); shown through `SMBAddress.redacted`.
    var remoteURL: String?
    var remoteUser: String?
    /// Set for a cloud destination (kind `.cloud`); `path` then only names it ("wasabi:bucket/PEX").
    var cloud: CloudDestination?
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    /// Copied through rclone after (or instead of) the drives, never written by the copy engine.
    var isCloud: Bool { kind == .cloud || cloud != nil }

    init(id: UUID = UUID(), path: String, name: String, kind: DestinationKind, receivesEveryCard: Bool = true,
         remoteURL: String? = nil, remoteUser: String? = nil, cloud: CloudDestination? = nil) {
        self.id = id; self.path = path; self.name = name; self.kind = kind; self.receivesEveryCard = receivesEveryCard
        self.remoteURL = remoteURL; self.remoteUser = remoteUser; self.cloud = cloud
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        path = try c.decode(String.self, forKey: .path)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? URL(fileURLWithPath: path).lastPathComponent
        kind = (try? c.decodeIfPresent(DestinationKind.self, forKey: .kind)) ?? .raid
        receivesEveryCard = try c.decodeIfPresent(Bool.self, forKey: .receivesEveryCard) ?? true
        remoteURL = try c.decodeIfPresent(String.self, forKey: .remoteURL)
        remoteUser = try c.decodeIfPresent(String.self, forKey: .remoteUser)
        cloud = try? c.decodeIfPresent(CloudDestination.self, forKey: .cloud)
        // A cloud destination whose details cannot be read stays a cloud destination (one that refuses to
        // run, with a reason), never a local folder named "remote:path" the copy engine would write to.
        if kind == .cloud && cloud == nil { cloud = CloudDestination(remote: "", path: "") }
        if cloud != nil { kind = .cloud }
    }
}

struct NotificationSettings: Codable, Equatable {
    /// ntfy server, e.g. https://ntfy.sh or a self-hosted one.
    var ntfyServer = ""
    var ntfyTopic = ""
    /// Slack-compatible incoming webhook (also works with Mattermost, Discord's /slack endpoint).
    /// Since the security review the address lives in the keychain (`Notifier.webhookAccount`);
    /// a value here was saved by an earlier version: still used, never deleted silently, cleared
    /// once the operator confirms the address in the keychain.
    var webhookURL = ""
    var onSealed = true
    var onFailure = true
    /// E-mail: the SMTP server, the account (its password is in the keychain, `Mailer.account`) and the two addresses.
    var mailServer = ""
    var mailUser = ""
    var mailFrom = ""
    var mailTo = ""

    init() {}

    /// The operator set the webhook address to `value` (empty: no webhook). It goes to the keychain;
    /// once the keychain holds exactly that (or nothing, when cleared), no copy is left in settings.json,
    /// so clearing really switches it off. If the keychain refuses, settings.json is left as it was.
    mutating func storeWebhook(_ value: String, store: (String) -> Bool, read: () -> String?) {
        guard store(value) else { return }
        let held = read() ?? ""
        if held == value { webhookURL = "" }
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        mailServer = try c.decodeIfPresent(String.self, forKey: .mailServer) ?? ""
        mailUser = try c.decodeIfPresent(String.self, forKey: .mailUser) ?? ""
        mailFrom = try c.decodeIfPresent(String.self, forKey: .mailFrom) ?? ""
        mailTo = try c.decodeIfPresent(String.self, forKey: .mailTo) ?? ""
        ntfyServer = try c.decodeIfPresent(String.self, forKey: .ntfyServer) ?? ""
        ntfyTopic = try c.decodeIfPresent(String.self, forKey: .ntfyTopic) ?? ""
        webhookURL = try c.decodeIfPresent(String.self, forKey: .webhookURL) ?? ""
        onSealed = try c.decodeIfPresent(Bool.self, forKey: .onSealed) ?? true
        onFailure = try c.decodeIfPresent(Bool.self, forKey: .onFailure) ?? true
    }
}

struct TapeSettings: Codable, Equatable {
    /// "ltfs" for a real drive, "simulated" for a folder-backed library (tests, demos, training).
    var driver = "ltfs"
    var simulatedLibrary = AppSettings.folder.appendingPathComponent("SimulatedTapes").path
    var drive = "0"
    /// New tapes are named prefix + number, e.g. ARCLTO8_ + 118.
    var newTapePrefix = "LTO8_"
    var generation = 8
    /// Zero-pad tape numbers to this many digits (Cobalt: 3). 0 = leave as written.
    var padDigits = 0
    var cockpitURL = ""
    var exportFolder = AppSettings.folder.appendingPathComponent("Export").path
    /// Folders this Mac may archive from. Empty: any folder (as before). When set, a unit
    /// (a Cockpit composition item or a dropped folder) outside them is refused.
    var archiveRoots: [String] = []
    /// Keep the Mac out of its idle power state while a tape is written (`FullSpeedHold`).
    var fullSpeed = true
    /// Drives of the simulated library (tests, demos, training).
    var simulatedDrives = 2
    /// How TAPE writes: "single" (one drive), "spread" (the films split across the drives, each
    /// writing its own tape) or "duplicate" (every film on two tapes, one per drive).
    var writeMode = "single"

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let b = TapeSettings()
        driver = try c.decodeIfPresent(String.self, forKey: .driver) ?? b.driver
        simulatedLibrary = try c.decodeIfPresent(String.self, forKey: .simulatedLibrary) ?? b.simulatedLibrary
        drive = try c.decodeIfPresent(String.self, forKey: .drive) ?? b.drive
        newTapePrefix = try c.decodeIfPresent(String.self, forKey: .newTapePrefix) ?? b.newTapePrefix
        generation = try c.decodeIfPresent(Int.self, forKey: .generation) ?? b.generation
        padDigits = try c.decodeIfPresent(Int.self, forKey: .padDigits) ?? b.padDigits
        cockpitURL = try c.decodeIfPresent(String.self, forKey: .cockpitURL) ?? b.cockpitURL
        exportFolder = try c.decodeIfPresent(String.self, forKey: .exportFolder) ?? b.exportFolder
        archiveRoots = (try? c.decodeIfPresent([String].self, forKey: .archiveRoots)) ?? b.archiveRoots
        fullSpeed = try c.decodeIfPresent(Bool.self, forKey: .fullSpeed) ?? b.fullSpeed
        simulatedDrives = (try? c.decodeIfPresent(Int.self, forKey: .simulatedDrives)).flatMap { $0 } ?? b.simulatedDrives
        writeMode = (try? c.decodeIfPresent(String.self, forKey: .writeMode)).flatMap { $0 } ?? b.writeMode
    }
}

/// What belongs to this Mac and its operator, not to a shoot: `preferences.json`.
/// Every field decodes with a default, so a file from an older version is upgraded, never replaced.
struct Preferences: Codable, Equatable {
    /// The project OFFLOAD opens with (the last one used).
    var currentProjectID: UUID?
    /// COPY: drives and folders copied as they are (`dataTemplate`), checksums, verification. No project.
    var copyPreset = Preset()
    /// Who signs COPY and TAPE MHLs and certificates (a project has its own DIT for OFFLOAD).
    var operatorName = ""
    var nextReportNumber = 1
    var rules: [WatchRule] = []
    var notifications = NotificationSettings()
    /// Keep watching from the menu bar when the window is closed.
    var keepRunningInMenuBar = true
    var tape = TapeSettings()
    /// Cloud uploads running at the same time (each sends several files at once).
    var cloudUploadsAtOnce = 2
    /// OFFLOAD and COPY: copies running at the same time. 0: automatic — the speed of the sources and
    /// destinations is measured before a batch and as many run as the destinations take (Paul,
    /// 2026-12-09); 1: one after the other, as before; more: that many, one per source drive.
    var copiesAtOnce = 0
    /// COPY › From Cockpit: the address (its token is in the keychain). Not TAPE's: that one is the archive Mac's.
    var cockpitCopiesURL = ""
    var updates = UpdateSettings()
    /// SYNC: filters kept under a name, to use again in another sync.
    var syncFilters: [SyncFilterTemplate] = []

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let base = Preferences()
        currentProjectID = try? c.decodeIfPresent(UUID.self, forKey: .currentProjectID)
        copyPreset = (try? c.decodeIfPresent(Preset.self, forKey: .copyPreset)) ?? base.copyPreset
        operatorName = (try? c.decodeIfPresent(String.self, forKey: .operatorName)) ?? ""
        nextReportNumber = (try? c.decodeIfPresent(Int.self, forKey: .nextReportNumber)) ?? 1
        rules = (try? c.decodeIfPresent([WatchRule].self, forKey: .rules)) ?? []
        notifications = (try? c.decodeIfPresent(NotificationSettings.self, forKey: .notifications)) ?? NotificationSettings()
        keepRunningInMenuBar = (try? c.decodeIfPresent(Bool.self, forKey: .keepRunningInMenuBar)) ?? true
        tape = (try? c.decodeIfPresent(TapeSettings.self, forKey: .tape)) ?? TapeSettings()
        cloudUploadsAtOnce = (try? c.decodeIfPresent(Int.self, forKey: .cloudUploadsAtOnce)) ?? 2
        copiesAtOnce = min(max((try? c.decodeIfPresent(Int.self, forKey: .copiesAtOnce)) ?? 0, 0), 8)
        cockpitCopiesURL = (try? c.decodeIfPresent(String.self, forKey: .cockpitCopiesURL)) ?? ""
        updates = (try? c.decodeIfPresent(UpdateSettings.self, forKey: .updates)) ?? UpdateSettings()
        syncFilters = (try? c.decodeIfPresent([SyncFilterTemplate].self, forKey: .syncFilters)) ?? []
    }
}

/// A shoot, for OFFLOAD only: one `<name>.arproj` file per project in `Projects/` (ProjectFiles.swift).
/// COPY and TAPE need none.
struct Project: Codable, Equatable, Identifiable {
    var id = UUID()
    var info = ProjectInfo(name: "Project", shootDay: "DAY01", operatorName: "", cameraLetter: "A", nextCounter: 1)
    /// Folder template for shoot cards, checksums, verification, certificate, picture report, eject, night shoots.
    var preset = Preset()
    /// The destinations (from the list shared by every project and COPY) this project's cards go to.
    var destinationIDs: [UUID] = []

    init(id: UUID = UUID(), info: ProjectInfo? = nil, preset: Preset = Preset(), destinationIDs: [UUID] = []) {
        self.id = id
        if let info { self.info = info }
        self.preset = preset
        self.destinationIDs = destinationIDs
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let base = Project()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        info = (try? c.decodeIfPresent(ProjectInfo.self, forKey: .info)) ?? base.info
        preset = (try? c.decodeIfPresent(Preset.self, forKey: .preset)) ?? base.preset
        destinationIDs = (try? c.decodeIfPresent([UUID].self, forKey: .destinationIDs)) ?? []
    }
}

/// A project as the project menu lists it.
struct ProjectSummary: Identifiable, Equatable {
    let id: UUID
    let name: String
    let shootDay: String
    let modified: Date
    /// Its .arproj file; nil for the open project before it was first saved.
    var file: URL? = nil
}

/// Everything the app works with: the preferences, the destinations every workspace shares, and the
/// project OFFLOAD has open. Saved as three kinds of files in Application Support/AlphaReplica —
/// `preferences.json`, `destinations.json` and `Projects/<name>.arproj` — each only when it changed.
/// `project`, `preset`, `rules`… keep the names the app used when all of it was one settings.json.
struct AppSettings: Equatable {
    var preferences = Preferences()
    var destinations: [DestinationConfig] = []
    var currentProject = Project()

    init() {}

    /// The open project's name, shoot day, DIT, camera letter, card counter.
    var project: ProjectInfo {
        get { currentProject.info }
        set { currentProject.info = newValue }
    }
    /// OFFLOAD's preset: the open project's.
    var preset: Preset {
        get { currentProject.preset }
        set { currentProject.preset = newValue }
    }
    /// COPY's preset (and TAPE's checksums): the preferences'.
    var copyPreset: Preset {
        get { preferences.copyPreset }
        set { preferences.copyPreset = newValue }
    }
    func preset(for mode: SourceMode) -> Preset { mode == .offload ? preset : copyPreset }

    /// The destinations a workspace shows: the open project's for OFFLOAD, every one for COPY.
    func destinations(for mode: SourceMode) -> [DestinationConfig] {
        mode == .offload ? destinations.filter { currentProject.destinationIDs.contains($0.id) } : destinations
    }

    var rules: [WatchRule] { get { preferences.rules } set { preferences.rules = newValue } }
    var nextReportNumber: Int { get { preferences.nextReportNumber } set { preferences.nextReportNumber = newValue } }
    var notifications: NotificationSettings { get { preferences.notifications } set { preferences.notifications = newValue } }
    var keepRunningInMenuBar: Bool { get { preferences.keepRunningInMenuBar } set { preferences.keepRunningInMenuBar = newValue } }
    var tape: TapeSettings { get { preferences.tape } set { preferences.tape = newValue } }
    var cloudUploadsAtOnce: Int { get { preferences.cloudUploadsAtOnce } set { preferences.cloudUploadsAtOnce = newValue } }
    var copiesAtOnce: Int { get { preferences.copiesAtOnce } set { preferences.copiesAtOnce = newValue } }
    var updates: UpdateSettings { get { preferences.updates } set { preferences.updates = newValue } }

    /// Shares saved by an earlier version as smb://user:password@server/share: the password goes to the
    /// keychain (`store(account, password)`), or is dropped when the keychain refuses it; the address
    /// keeps server and share, the user name is kept. Nothing else changes. Returns what to tell the operator.
    mutating func moveSMBPasswordsToKeychain(store: (String, String) -> Bool) -> [String] {
        var notes: [String] = []
        for i in destinations.indices {
            guard let r = destinations[i].remoteURL else { continue }
            let parts = SMBAddress.split(r)
            guard let pw = parts.password else { continue }
            let kept = !pw.isEmpty && store(SMB.keychainAccount(for: parts.url), pw)
            destinations[i].remoteURL = parts.url
            if destinations[i].remoteUser?.isEmpty ?? true { destinations[i].remoteUser = parts.user }
            notes.append(kept ? "The password for \(parts.url) was moved from settings.json to the keychain."
                              : "The password for \(parts.url) was removed from settings.json (the keychain did not take it). Connect to the share again to enter it.")
        }
        return notes
    }

    // MARK: Files

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AlphaReplica", isDirectory: true)
    }
    static var reportsFolder: URL { folder.appendingPathComponent("Reports", isDirectory: true) }
    static func preferencesURL(in f: URL) -> URL { f.appendingPathComponent("preferences.json") }
    static func destinationsURL(in f: URL) -> URL { f.appendingPathComponent("destinations.json") }
    static func projectsFolder(in f: URL) -> URL { f.appendingPathComponent("Projects", isDirectory: true) }
    /// The file of project `id` in the settings folder `f`, if it has one.
    static func projectURL(_ id: UUID, in f: URL) -> URL? { ProjectStore.file(for: id, in: projectsFolder(in: f)) }
    /// The single file of versions before projects; renamed once its content is in the new files.
    static func legacyURL(in f: URL) -> URL { f.appendingPathComponent("settings.json") }
    static func legacyKeptURL(in f: URL) -> URL { f.appendingPathComponent("settings.before-projects.json") }

    /// Reads the settings in `folder`. A settings.json from a version before projects is split into the
    /// new files (its project becomes the first one, with every destination), then kept beside them as
    /// settings.before-projects.json. A file that cannot be read is never overwritten: it is set aside
    /// as <name>.unreadable-<date>.json first.
    static func load(from folder: URL = folder) -> AppSettings {
        let fm = FileManager.default
        if !fm.fileExists(atPath: preferencesURL(in: folder).path), fm.fileExists(atPath: legacyURL(in: folder).path) {
            return migrate(in: folder)
        }
        var s = AppSettings()
        if let p: Preferences = read(preferencesURL(in: folder)) { s.preferences = p }
        if let d: [DestinationConfig] = read(destinationsURL(in: folder)) { s.destinations = d }
        ProjectStore.migrateJSON(in: projectsFolder(in: folder), destinations: s.destinations)
        let projects = projectList(in: folder)
        let id = s.preferences.currentProjectID.flatMap { id in projects.contains { $0.id == id } ? id : nil } ?? projects.first?.id
        if let p = projects.first(where: { $0.id == id })?.file.flatMap(ProjectFile.read)?.project {
            s.currentProject = p
        } else {
            // A first launch, or no project left: one, offloading to every destination there is.
            s.currentProject.destinationIDs = s.destinations.map(\.id)
        }
        s.preferences.currentProjectID = s.currentProject.id
        return s
    }

    /// A settings.json from before projects: preferences (with COPY's checksums and template, the rules,
    /// the DIT as the operator who signs copies), the destinations, and one project offloading to all of them.
    static func migrate(in folder: URL) -> AppSettings {
        let legacyURL = legacyURL(in: folder)
        guard let old: LegacySettings = read(legacyURL) else { return load(from: folder) }  // set aside: start fresh
        var s = AppSettings()
        s.destinations = old.destinations
        s.currentProject = Project(info: old.project, preset: old.preset, destinationIDs: old.destinations.map(\.id))
        var p = Preferences()
        p.currentProjectID = s.currentProject.id
        p.copyPreset = old.preset
        p.operatorName = old.project.operatorName
        p.nextReportNumber = old.nextReportNumber
        p.rules = old.rules
        p.notifications = old.notifications
        p.keepRunningInMenuBar = old.keepRunningInMenuBar
        p.tape = old.tape
        p.cloudUploadsAtOnce = old.cloudUploadsAtOnce
        p.updates = old.updates
        s.preferences = p
        // A password an earlier version kept in an smb:// address is never written to the new files: it stays
        // in memory until the app moves it to the keychain (OffloadModel.init), which saves again.
        var written = s
        for i in written.destinations.indices {
            guard let r = written.destinations[i].remoteURL else { continue }
            let parts = SMBAddress.split(r)
            written.destinations[i].remoteURL = parts.url
            if written.destinations[i].remoteUser?.isEmpty ?? true { written.destinations[i].remoteUser = parts.user }
        }
        if written.save(to: folder, previous: nil) {
            keepLegacy(legacyURL, as: legacyKeptURL(in: folder))
        }
        return s
    }

    /// The old file is kept beside the new ones as it was, except a password an earlier version left in an
    /// smb:// address (it goes to the keychain when the app starts; no copy of it stays in a file).
    static func keepLegacy(_ url: URL, as kept: URL) {
        guard let data = try? Data(contentsOf: url),
              var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            try? FileManager.default.moveItem(at: url, to: kept)
            return
        }
        if var list = json["destinations"] as? [[String: Any]] {
            for i in list.indices {
                if let r = list[i]["remoteURL"] as? String { list[i]["remoteURL"] = SMBAddress.split(r).url }
            }
            json["destinations"] = list
        }
        if let out = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
           (try? out.write(to: kept, options: .atomic)) != nil {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Writes what changed since `previous` (everything when nil). False if a file could not be written.
    /// The open project's file also carries a copy of its destinations, so it is written again when they change.
    @discardableResult
    func save(to folder: URL = folder, previous: AppSettings?) -> Bool {
        var ok = true
        if previous?.preferences != preferences { ok = Self.write(preferences, to: Self.preferencesURL(in: folder)) && ok }
        if previous?.destinations != destinations { ok = Self.write(destinations, to: Self.destinationsURL(in: folder)) && ok }
        if previous?.currentProject != currentProject || previous?.destinations(for: .offload) != destinations(for: .offload) {
            ok = ProjectStore.save(currentProject, destinations: destinations(for: .offload), in: Self.projectsFolder(in: folder)) != nil && ok
        }
        return ok
    }

    /// Every project in `folder`, the most recently changed first. Files that cannot be read are left alone.
    static func projectList(in folder: URL) -> [ProjectSummary] { ProjectStore.list(in: projectsFolder(in: folder)) }

    static func readProject(_ id: UUID, in folder: URL) -> Project? { projectURL(id, in: folder).flatMap(ProjectFile.read)?.project }

    static func write<T: Encodable>(_ value: T, to url: URL) -> Bool {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try e.encode(value).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// The decoded file; nil if there is none. A file that exists but cannot be decoded is moved aside
    /// (never overwritten later) and nil is returned.
    static func read<T: Decodable>(_ url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        if let v = try? JSONDecoder().decode(T.self, from: d) { return v }
        let aside = url.deletingPathExtension().path + ".unreadable-\(Int(Date().timeIntervalSince1970)).json"
        try? FileManager.default.moveItem(at: url, to: URL(fileURLWithPath: aside))
        return nil
    }
}

/// settings.json as versions before projects wrote it (one file for everything); read once, to migrate.
struct LegacySettings: Decodable {
    var project = ProjectInfo(name: "Project", shootDay: "DAY01", operatorName: "", cameraLetter: "A", nextCounter: 1)
    var preset = Preset()
    var destinations: [DestinationConfig] = []
    var nextReportNumber = 1
    var rules: [WatchRule] = []
    var notifications = NotificationSettings()
    var keepRunningInMenuBar = true
    var tape = TapeSettings()
    var cloudUploadsAtOnce = 2
    var updates = UpdateSettings()

    enum CodingKeys: String, CodingKey {
        case project, preset, destinations, nextReportNumber, rules, notifications, keepRunningInMenuBar, tape, cloudUploadsAtOnce, updates
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let base = Preferences()
        project = (try? c.decodeIfPresent(ProjectInfo.self, forKey: .project)) ?? project
        preset = (try? c.decodeIfPresent(Preset.self, forKey: .preset)) ?? Preset()
        destinations = (try? c.decodeIfPresent([DestinationConfig].self, forKey: .destinations)) ?? []
        nextReportNumber = (try? c.decodeIfPresent(Int.self, forKey: .nextReportNumber)) ?? 1
        rules = (try? c.decodeIfPresent([WatchRule].self, forKey: .rules)) ?? []
        notifications = (try? c.decodeIfPresent(NotificationSettings.self, forKey: .notifications)) ?? base.notifications
        keepRunningInMenuBar = (try? c.decodeIfPresent(Bool.self, forKey: .keepRunningInMenuBar)) ?? true
        tape = (try? c.decodeIfPresent(TapeSettings.self, forKey: .tape)) ?? base.tape
        cloudUploadsAtOnce = (try? c.decodeIfPresent(Int.self, forKey: .cloudUploadsAtOnce)) ?? 2
        updates = (try? c.decodeIfPresent(UpdateSettings.self, forKey: .updates)) ?? base.updates
    }
}
