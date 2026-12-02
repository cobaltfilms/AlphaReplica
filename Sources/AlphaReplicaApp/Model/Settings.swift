import Foundation
import SwiftUI
import ReplicaKit
import ReplicaCloud
import ReplicaUpdate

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
    }
}

/// Everything persisted between launches, as one JSON file in Application Support.
/// Every field decodes with a default, so a settings file from an older version
/// is upgraded instead of being replaced by an empty one.
struct AppSettings: Codable, Equatable {
    var project = ProjectInfo(name: "Project", shootDay: "DAY01", operatorName: "", cameraLetter: "A", nextCounter: 1)
    var preset = Preset()
    var destinations: [DestinationConfig] = []
    var nextReportNumber = 1
    var rules: [WatchRule] = []
    var notifications = NotificationSettings()
    /// Keep watching from the menu bar when the window is closed.
    var keepRunningInMenuBar = true
    var tape = TapeSettings()
    /// Cloud uploads running at the same time (each sends several files at once).
    var cloudUploadsAtOnce = 2
    var updates = UpdateSettings()

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let base = AppSettings()
        project = (try? c.decodeIfPresent(ProjectInfo.self, forKey: .project)) ?? base.project
        preset = (try? c.decodeIfPresent(Preset.self, forKey: .preset)) ?? base.preset
        destinations = (try? c.decodeIfPresent([DestinationConfig].self, forKey: .destinations)) ?? []
        nextReportNumber = (try? c.decodeIfPresent(Int.self, forKey: .nextReportNumber)) ?? 1
        rules = (try? c.decodeIfPresent([WatchRule].self, forKey: .rules)) ?? []
        notifications = (try? c.decodeIfPresent(NotificationSettings.self, forKey: .notifications)) ?? NotificationSettings()
        keepRunningInMenuBar = (try? c.decodeIfPresent(Bool.self, forKey: .keepRunningInMenuBar)) ?? true
        tape = (try? c.decodeIfPresent(TapeSettings.self, forKey: .tape)) ?? TapeSettings()
        cloudUploadsAtOnce = (try? c.decodeIfPresent(Int.self, forKey: .cloudUploadsAtOnce)) ?? 2
        updates = (try? c.decodeIfPresent(UpdateSettings.self, forKey: .updates)) ?? UpdateSettings()
    }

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

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AlphaReplica", isDirectory: true)
    }
    static var fileURL: URL { folder.appendingPathComponent("settings.json") }
    static var reportsFolder: URL { folder.appendingPathComponent("Reports", isDirectory: true) }

    /// Never silently start from scratch over a file that exists: if it cannot be
    /// read, it is set aside as settings.unreadable-<date>.json first.
    static func load(from url: URL = fileURL) -> AppSettings {
        guard let d = try? Data(contentsOf: url) else { return AppSettings() }
        if let s = try? JSONDecoder().decode(AppSettings.self, from: d) { return s }
        let aside = url.deletingLastPathComponent().appendingPathComponent("settings.unreadable-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: url, to: aside)
        return AppSettings()
    }

    func save(to url: URL = fileURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(self).write(to: url, options: .atomic)
    }
}
