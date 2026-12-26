import Foundation
import SwiftUI
import ReplicaHash
import ReplicaEngine
import ReplicaBatch
import ReplicaKit
import ReplicaReports
import ReplicaMedia
import ReplicaCloud

/// OFFLOAD is the shoot: camera and sound cards, filed by day and media, eject guard.
/// COPY is a plain verified copy of a drive or folder, kept as it is under its own name.
enum SourceMode: String, Codable, CaseIterable {
    case offload, copy
    var title: String { self == .offload ? "Offload" : "Copy" }
}

/// A card, drive or folder offered as a source.
struct SourceItem: Identifiable, Equatable {
    var id: String { url.path }
    var url: URL
    var name: String
    var label: String
    var info: CardInfo
    var usedBytes: UInt64
    var capacity: UInt64?
    var isEjectable: Bool
    var isFolder: Bool
    /// Destinations this source goes to.
    var targets: Set<UUID>
    var mode: SourceMode
    /// Set when a watch rule brought it in.
    var ruleID: UUID?
    /// Who the card is (mounted cards only), to recognise one found failing before.
    var identity: CardIdentity?
    /// Its files are being measured: `usedBytes` is the file system's figure until then.
    var measuring = false
}

/// One source → its destinations, queued, running or finished.
final class TransferJob: ObservableObject, Identifiable {
    enum State: String { case queued, running, sealed, copied, failed, interrupted }

    let id = UUID()
    let sourceID: String
    let label: String
    let info: CardInfo
    let spec: CopyJobSpec
    let destinationIDs: [UUID]
    let mode: SourceMode
    let ruleID: UUID?
    /// The project a shoot card was offloaded for (nil for COPY), and the preset in force when it
    /// started: what its certificate, history entry and eject follow, even if another project is
    /// opened meanwhile.
    var project: ProjectInfo?
    /// OFFLOAD: each drive destination's shoot-day folder (PEX/DAY04_261203), in the order of
    /// `spec.destinations`, where a copy of the report goes once it is written.
    var dayFolders: [URL] = []
    /// The card's identity, to record it if it turns out to be failing.
    var cardIdentity: CardIdentity?
    var preset = Preset()
    /// ARRIRAW offloaded as HDE (`HDEOffloadEngine`): the destinations get the HDE only.
    var hdeOffload = false
    /// Copies (journal ids) this one starts after, because it fills a folder they fill too.
    var waitsFor: Set<UUID> = []
    @Published var state: State = .queued
    @Published var phase: CopyPhase = .scanning
    @Published var progress: CopyProgress?
    @Published var result: CopyResult?
    @Published var log: [LogLine] = []
    @Published var certificate: URL?
    /// The picture report is being built (clips done, clips): the certificate comes with it, a minute or
    /// more after the seal when every clip goes through a vendor tool.
    @Published var reportBuilding: (done: Int, of: Int)?
    /// ARRIRAW → HDE step: nil (not started), "running", "done", "failed".
    @Published var hde: String?
    /// Uploads of this card to cloud destinations: they start from its sealed drive copy.
    @Published var cloud: [CloudJob] = []
    var startedAt: Date?
    /// Several copies at once (`ParallelPlanner`): what this copy reads from and writes to, as devices
    /// (a disk, a server), and what it was expected to send when it started.
    var sourceDevice: String?
    var destinationDevices: [String] = []
    var plannedRate: Double = 0
    /// Set when the copies at once come down and this one goes back in the queue: why, for its log.
    var putBackBecause: String?
    /// When the current phase started and where each lane stood then — rates and time left per phase.
    private(set) var phaseStartedAt: Date?
    private(set) var phaseBaseline: [UInt64] = []
    private var phaseOf: CopyPhase?

    func update(_ p: CopyProgress) {
        if p.phase != phaseOf {
            phaseOf = p.phase
            phaseStartedAt = Date()
            phaseBaseline = p.phase == .copying ? Array(repeating: 0, count: p.destinationBytes.count) : p.destinationBytes
        }
        progress = p
    }

    /// Bytes per second of lane `i` in the current phase.
    func rate(lane i: Int) -> Double? {
        guard let p = progress, let start = phaseStartedAt, i < p.destinationBytes.count else { return nil }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 1 else { return nil }
        let done = p.phase == .copying ? p.sourceBytesRead : p.destinationBytes[i] - min(phaseBaseline[safe: i] ?? 0, p.destinationBytes[i])
        return done > 0 ? Double(done) / elapsed : nil
    }

    /// Seconds left in the current phase: copying follows the source; read-back ends with the slowest destination.
    var secondsLeft: Double? {
        guard let p = progress, p.totalBytes > 0 else { return nil }
        switch p.phase {
        case .copying:
            guard let r = rate(lane: 0) else { return nil }
            return Double(p.totalBytes - min(p.sourceBytesRead, p.totalBytes)) / r
        case .verifying:
            var worst: Double?
            for i in p.destinationBytes.indices {
                let left = Double(p.totalBytes - min(p.destinationBytes[i], p.totalBytes))
                if left == 0 { continue }
                guard let r = rate(lane: i) else { return nil }
                worst = max(worst ?? 0, left / r)
            }
            return worst ?? 0
        default: return nil
        }
    }

    struct LogLine: Identifiable { let id = UUID(); let date: Date; let text: String; let level: Level
        enum Level { case info, warning, error } }

    init(sourceID: String, label: String, info: CardInfo, spec: CopyJobSpec, destinationIDs: [UUID], mode: SourceMode = .offload, ruleID: UUID? = nil) {
        self.sourceID = sourceID; self.label = label; self.info = info; self.spec = spec; self.destinationIDs = destinationIDs
        self.mode = mode; self.ruleID = ruleID
    }

    var isActive: Bool { state == .queued || state == .running }
    func append(_ text: String, _ level: LogLine.Level = .info) { log.append(LogLine(date: Date(), text: text, level: level)) }
}

struct HistoryEntry: Codable, Identifiable {
    var id: UUID
    var date: Date
    var project: String
    var shootDay: String
    var card: String
    var files: Int
    var bytes: UInt64
    var sealed: Bool
    var destinations: [String]
    var states: [String]
    var certificate: String?
    var mode: SourceMode = .offload

    init(id: UUID, date: Date, project: String, shootDay: String, card: String, files: Int, bytes: UInt64, sealed: Bool,
         destinations: [String], states: [String], certificate: String?, mode: SourceMode = .offload) {
        self.id = id; self.date = date; self.project = project; self.shootDay = shootDay; self.card = card; self.files = files
        self.bytes = bytes; self.sealed = sealed; self.destinations = destinations; self.states = states
        self.certificate = certificate; self.mode = mode
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); date = try c.decode(Date.self, forKey: .date)
        project = try c.decodeIfPresent(String.self, forKey: .project) ?? ""
        shootDay = try c.decodeIfPresent(String.self, forKey: .shootDay) ?? ""
        card = try c.decodeIfPresent(String.self, forKey: .card) ?? ""
        files = try c.decodeIfPresent(Int.self, forKey: .files) ?? 0
        bytes = try c.decodeIfPresent(UInt64.self, forKey: .bytes) ?? 0
        sealed = try c.decodeIfPresent(Bool.self, forKey: .sealed) ?? false
        destinations = try c.decodeIfPresent([String].self, forKey: .destinations) ?? []
        states = try c.decodeIfPresent([String].self, forKey: .states) ?? []
        certificate = try c.decodeIfPresent(String.self, forKey: .certificate)
        mode = (try? c.decodeIfPresent(SourceMode.self, forKey: .mode)) ?? .offload
    }
}

@MainActor
final class OffloadModel: ObservableObject {
    @Published var settings: AppSettings { didSet { if settings != oldValue { settingsChanged(from: oldValue) } } }
    @Published var volumes: [MountedVolume] = []
    @Published var sources: [SourceItem] = []
    @Published var jobs: [TransferJob] = []
    @Published var selectedSourceID: String?
    @Published var selectedJobID: UUID?
    @Published var history: [HistoryEntry] = []
    @Published var ejectWarning: SourceItem?
    @Published var lastError: String?
    /// A project file opened from elsewhere for a project this Mac already has, differently: replace or keep both?
    @Published var projectImport: ProjectImport?
    /// Which tab the right-hand pane of OFFLOAD and COPY shows (0 Destinations, 1 Project / Settings).
    @Published var paneTab: [SourceMode: Int] = [:]
    @Published var showingNewProject = false
    /// AlphaReplica's cloud accounts (rclone remotes) and rclone's state ("rclone 1.76.0" or why it cannot run).
    @Published var cloudAccounts: [CloudRemote] = []
    @Published var cloudStatus: String?
    var cloudCopiers: [UUID: CloudCopier] = [:]
    let rclone = RcloneProvider()

    /// Volumes the operator moved out of the sources (kept as "other drives").
    private var dismissedSources: Set<String> = []
    private let monitor = VolumeMonitor()
    private let unreadableMonitor = UnreadableCardMonitor()
    /// Cards in a reader that macOS could not mount (blank, foreign, or failing).
    @Published var unreadableCards: [UnreadableCard] = []
    /// The copies running, one engine each (several at once, see `runNext`).
    private var engines: [UUID: CopyRunner] = [:]
    private let persist: Bool
    /// Where certificates go. Tests and the self-test point it at a temporary folder.
    var reportsFolder = AppSettings.reportsFolder
    /// Cards found failing or worn, recognised when they are inserted again.
    @Published var failingCards = FailingCards() { didSet { if failingCards != oldValue, let f = settingsFolder, persist { failingCards.save(to: f) } } }
    let journal: Journal?
    /// Batches prepared from the command line and not over (Batches.swift).
    @Published var batches: [PreparedBatch] = []
    var batchStore: BatchStore?
    var batchPresence: BatchStore.Presence?
    var knownBatches: Set<String> = []
    var batchTimer: Timer?
    /// COPY › From Cockpit (CockpitCopies.swift).
    private(set) lazy var cockpitCopies = CockpitCopies(model: self, folder: settingsFolder)
    private var watchers: [UUID: FolderWatcher] = [:]
    private var settle: [UUID: SettleTracker] = [:]
    private var settleTimer: Timer?
    private var reconnectTimer: Timer?

    /// Where preferences, destinations and projects are saved (nil: kept in memory only, as in the
    /// self-test). The app's own folder when `persist`.
    let settingsFolder: URL?

    init(settings: AppSettings? = nil, persist: Bool = true, settingsFolder: URL? = nil, journal: Journal? = try? Journal()) {
        let folder = settingsFolder ?? (persist ? AppSettings.folder : nil)
        self.settingsFolder = folder
        self.settings = settings ?? folder.map { AppSettings.load(from: $0) } ?? AppSettings()
        self.persist = persist
        self.journal = journal
        if persist {
            loadHistory()
            if let folder { failingCards = FailingCards.load(from: folder) }
            // An earlier version could keep smb://user:password@… in settings.json: move it out, keep the rest.
            var s = self.settings
            let notes = s.moveSMBPasswordsToKeychain { account, pw in Keychain.set(pw, account: account) && Keychain.get(account) == pw }
            if !notes.isEmpty {
                if let folder { s.save(to: folder, previous: self.settings) }
                self.settings = s
                lastError = notes.joined(separator: "\n")
            }
        }
    }

    func startMonitoring() {
        monitor.onChange = { [weak self] vols in self?.volumesChanged(vols); self?.unreadableMonitor.recheck() }
        monitor.start()
        unreadableMonitor.onChange = { [weak self] cards in self?.unreadableCardsChanged(cards) }
        unreadableMonitor.start()
        rebuildFolderWatchers()
        if persist && batchStore == nil { startBatches(BatchStore(root: BatchStore.defaultRoot)) }
        if persist { cockpitCopies.start() }
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reconnectShares() }
        }
        reconnectShares()
    }

    private func settingsChanged(from old: AppSettings) {
        if let f = settingsFolder { settings.save(to: f, previous: old) }
        if settings.rules != old.rules { rebuildFolderWatchers() }
        // More copies at once allowed: the waiting ones start now, not when the running one ends.
        if settings.copiesAtOnce != old.copiesAtOnce { runNext() }
    }

    // MARK: Volumes → sources

    private func isDestinationHost(_ v: MountedVolume) -> Bool {
        settings.destinations.contains { $0.path == v.url.path || $0.path.hasPrefix(v.url.path + "/") }
    }

    private func volumesChanged(_ vols: [MountedVolume]) {
        let before = Set(volumes.map(\.url.path))
        volumes = vols
        let paths = Set(vols.map(\.url.path))
        sources.removeAll { !$0.isFolder && !paths.contains($0.url.path) }
        dismissedSources.formIntersection(paths)
        for v in vols where !sources.contains(where: { $0.url.path == v.url.path }) && !dismissedSources.contains(v.url.path) {
            // External, local, not hosting a destination. (Ejectable/removable flags are unreliable for SSDs.)
            guard !v.isInternal, !v.isNetwork, !isDestinationHost(v) else { continue }
            let justMounted = !before.contains(v.url.path)
            let url = v.url, name = v.name
            Task.detached(priority: .userInitiated) {
                let info = CardDetector.detect(root: url, volumeName: name)
                await MainActor.run { self.volumeDetected(v, info: info, justMounted: justMounted) }
            }
        }
    }

    func volumeDetected(_ v: MountedVolume, info: CardInfo, justMounted: Bool) {
        guard !sources.contains(where: { $0.url.path == v.url.path }) else { return }
        // A rule wins: it says where this drive goes and starts it.
        if let rule = settings.rules.first(where: { $0.matches(volumeName: v.name, info: info) && !$0.destinationIDs.isEmpty }) {
            let mode: SourceMode = { if case .anyCard = rule.trigger { return .offload }; return .copy }()
            addSource(url: v.url, name: v.name, info: info, used: v.used, capacity: v.total, ejectable: true, folder: false,
                      mode: mode, targets: Set(rule.destinationIDs), ruleID: rule.id)
            if justMounted || !jobs.contains(where: { $0.sourceID == v.url.path }) {
                if let s = sources.first(where: { $0.id == v.url.path }) { enqueue(s); runNext() }
            }
            return
        }
        // Cards go to OFFLOAD; other drives wait under COPY › Other drives until chosen.
        guard info.media != .data else { return }
        addSource(url: v.url, name: v.name, info: info, used: v.used, capacity: v.total, ejectable: true, folder: false, mode: .offload)
    }

    /// Mounted volumes that are neither a source nor hosting a destination.
    var otherDrives: [MountedVolume] {
        volumes.filter { v in !sources.contains { $0.url.path == v.url.path } && !isDestinationHost(v) && !v.isInternal }
    }

    func sources(in mode: SourceMode) -> [SourceItem] { sources.filter { $0.mode == mode } }

    @discardableResult
    func addSource(url: URL, name: String, info: CardInfo, used: UInt64, capacity: UInt64?, ejectable: Bool, folder: Bool,
                   mode: SourceMode? = nil, targets: Set<UUID>? = nil, ruleID: UUID? = nil) -> SourceItem? {
        guard !sources.contains(where: { $0.url.path == url.path }) else { return nil }
        dismissedSources.remove(url.path)
        let m = mode ?? (info.media == .data ? .copy : .offload)
        let label: String
        if m == .copy {
            label = name
        } else {
            label = AutoLabel.label(for: info, volumeName: name, cameraLetter: settings.project.cameraLetter, nextCounter: settings.project.nextCounter)
            if info.reelName == nil && !CardDetector.isReelLike(name) { settings.project.nextCounter += 1 }
        }
        // OFFLOAD: the destinations every card goes to. COPY: every destination — unticking is one click,
        // and a source with no destination looked like a COPY tab that does nothing.
        let t = targets ?? Set(settings.destinations(for: m).filter { m == .offload ? $0.receivesEveryCard : true }.map(\.id))
        // A card's size is what its files hold, not what its file system counts as used: a CODEX drive
        // mounted read-only (UDF) says it is full whatever it holds (Paul, 2026-12-17: "1.92 TB / 1.92 TB"
        // for 21 clips). Measured from the files for every card, and for any drive that says it is full.
        let full = capacity.map { $0 > 0 && used >= $0 } ?? false
        let measure = !folder && (m == .offload || full)
        var s = SourceItem(url: url, name: name, label: label, info: info, usedBytes: used, capacity: capacity,
                           isEjectable: ejectable, isFolder: folder, targets: t, mode: m, ruleID: ruleID)
        if !folder { s.identity = CardIdentity.of(volume: url) }
        s.measuring = measure && full
        sources.append(s)
        if measure {
            let path = url.path
            Task.detached(priority: .utility) {
                let size = Self.folderSize(url)
                await MainActor.run {
                    if let i = self.sources.firstIndex(where: { $0.url.path == path }) { self.sources[i].usedBytes = size; self.sources[i].measuring = false }
                }
            }
        }
        if let known = failingRecord(for: s) {
            let df = DateFormatter(); df.dateStyle = .medium
            Notifier.post(title: "\(label): \(known.verdict == .unreliable ? "failing" : "worn") card",
                          body: "Found \(known.verdict == .unreliable ? "failing" : "worn") on \(df.string(from: known.date)) (\(known.label)). Copy what is on it, then put it aside: do not record on it again.",
                          failure: true, settings: settings.notifications)
        }
        if selectedSourceID == nil { selectedSourceID = url.path }
        return s
    }

    func addSourceFolder(_ url: URL, mode: SourceMode? = nil) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return }
        // Already a source (say a card in OFFLOAD, now added in COPY): it moves to the tab it was added
        // in and is selected. It used to be ignored without a word.
        if let existing = sources.first(where: { $0.url.path == url.path }) {
            if let m = mode, existing.mode != m { move(existing, to: m) }
            selectedSourceID = existing.id
            return
        }
        if let v = volumes.first(where: { $0.url.path == url.path }) {
            let info = CardDetector.detect(root: url, volumeName: v.name)
            addSource(url: url, name: v.name, info: info, used: v.used, capacity: v.total, ejectable: !v.isInternal, folder: false, mode: mode)
            return
        }
        let info = CardDetector.detect(root: url)
        addSource(url: url, name: url.lastPathComponent, info: info, used: 0, capacity: nil, ejectable: false, folder: true, mode: mode)
        let path = url.path
        Task.detached(priority: .utility) {
            let size = Self.folderSize(url)
            await MainActor.run { if let i = self.sources.firstIndex(where: { $0.url.path == path }) { self.sources[i].usedBytes = size } }
        }
    }

    nonisolated static func folderSize(_ url: URL) -> UInt64 {
        var total: UInt64 = 0
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles])
        while let f = e?.nextObject() as? URL {
            if let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true { total += UInt64(v.fileSize ?? 0) }
        }
        return total
    }

    func removeSource(_ s: SourceItem) {
        sources.removeAll { $0.id == s.id }
        if !s.isFolder { dismissedSources.insert(s.url.path) }
    }

    func rename(_ s: SourceItem, to label: String) {
        guard let i = sources.firstIndex(where: { $0.id == s.id }) else { return }
        let t = label.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { sources[i].label = t }
    }

    func move(_ s: SourceItem, to mode: SourceMode) {
        guard let i = sources.firstIndex(where: { $0.id == s.id }) else { return }
        sources[i].mode = mode
        if mode == .copy { sources[i].label = s.name }
    }

    func toggleLink(source: SourceItem, destination: UUID) {
        guard let i = sources.firstIndex(where: { $0.id == source.id }) else { return }
        if sources[i].targets.contains(destination) { sources[i].targets.remove(destination) } else { sources[i].targets.insert(destination) }
    }

    func link(sourceIDs: [String], to destination: UUID) {
        for id in sourceIDs { if let i = sources.firstIndex(where: { $0.id == id }) { sources[i].targets.insert(destination) } }
    }

    // MARK: Destinations

    /// Adds a folder to the destinations every workspace shares; `toProject` (from OFFLOAD) also gives
    /// it to the open project. A folder that is already a destination only joins the project.
    @discardableResult
    func addDestination(_ url: URL, kind: DestinationKind? = nil, remoteURL: String? = nil, remoteUser: String? = nil,
                        toProject: Bool = true) -> DestinationConfig? {
        if let known = settings.destinations.first(where: { $0.path == url.path }) {
            if toProject { addToProject(known) }
            return nil
        }
        let vol = volumes.first { url.path == $0.url.path || url.path.hasPrefix($0.url.path + "/") }
            ?? VolumeMonitor.list().first { url.path == $0.url.path || url.path.hasPrefix($0.url.path + "/") }
        let k = kind ?? Self.guessKind(name: vol?.name ?? url.lastPathComponent, volume: vol)
        let d = DestinationConfig(path: url.path, name: url.lastPathComponent, kind: k, receivesEveryCard: true,
                                  remoteURL: remoteURL, remoteUser: remoteUser)
        settings.destinations.append(d)
        if toProject { settings.currentProject.destinationIDs.append(d.id) }
        for i in sources.indices where (toProject && sources[i].mode == .offload) || sources[i].targets.isEmpty { sources[i].targets.insert(d.id) }
        // A volume that now hosts a destination is no longer offered as a source.
        sources.removeAll { s in !s.isFolder && (url.path == s.url.path || url.path.hasPrefix(s.url.path + "/")) }
        return d
    }

    nonisolated static func guessKind(name: String, volume: MountedVolume?) -> DestinationKind {
        let g = DestinationGuess.kind(name: name, isNetwork: volume?.isNetwork ?? false,
                                      isInternal: volume?.isInternal ?? true, totalBytes: volume?.total ?? 0)
        return DestinationKind(rawValue: g.rawValue) ?? .raid
    }

    func setKind(_ k: DestinationKind, for d: DestinationConfig) {
        if let i = settings.destinations.firstIndex(where: { $0.id == d.id }) { settings.destinations[i].kind = k }
    }

    /// Forgets a destination everywhere (COPY's Remove). Projects that are not open keep its id, which
    /// no longer matches anything.
    func removeDestination(_ d: DestinationConfig) {
        settings.destinations.removeAll { $0.id == d.id }
        settings.currentProject.destinationIDs.removeAll { $0 == d.id }
        for i in sources.indices { sources[i].targets.remove(d.id) }
        for i in settings.rules.indices { settings.rules[i].destinationIDs.removeAll { $0 == d.id } }
    }

    /// The open project's cards go there too (from now on: cards not started yet are linked to it).
    func addToProject(_ d: DestinationConfig) {
        guard !settings.currentProject.destinationIDs.contains(d.id) else { return }
        settings.currentProject.destinationIDs.append(d.id)
        if d.receivesEveryCard {
            for i in sources.indices where sources[i].mode == .offload && !hasStarted(sources[i]) { sources[i].targets.insert(d.id) }
        }
    }

    /// The open project's cards no longer go there; the destination stays for COPY and other projects.
    func removeFromProject(_ d: DestinationConfig) {
        settings.currentProject.destinationIDs.removeAll { $0 == d.id }
        for i in sources.indices where sources[i].mode == .offload { sources[i].targets.remove(d.id) }
    }

    private func hasStarted(_ s: SourceItem) -> Bool { jobs.contains { $0.sourceID == s.id && ($0.isActive || $0.state == .sealed || $0.state == .copied) } }

    // MARK: Projects

    /// Every project saved, the most recently used first.
    func projectList() -> [ProjectSummary] {
        guard let f = settingsFolder else { return [ProjectSummary(id: settings.currentProject.id, name: settings.project.name,
                                                                   shootDay: settings.project.shootDay, modified: Date())] }
        let list = AppSettings.projectList(in: f)
        return list.contains { $0.id == settings.currentProject.id } ? list
            : [ProjectSummary(id: settings.currentProject.id, name: settings.project.name, shootDay: settings.project.shootDay, modified: Date())] + list
    }

    /// Another project can be opened unless shoot cards are being copied for this one.
    var canSwitchProject: Bool { !jobs.contains { $0.mode == .offload && $0.isActive } }

    func openProject(_ id: UUID) {
        guard id != settings.currentProject.id else { return }
        guard canSwitchProject else { lastError = "Shoot cards are being copied for \(settings.project.name): open another project once they are done."; return }
        guard let f = settingsFolder, let p = AppSettings.readProject(id, in: f) else { lastError = "That project could not be read."; return }
        settings.currentProject = p
        settings.preferences.currentProjectID = p.id
        relinkWaitingCards()
    }

    /// A new project, opened at once: DAY01, card 1. `likeCurrent` keeps the open project's template,
    /// checksums and destinations (a second unit, a new season); otherwise it starts from the defaults
    /// with no destination.
    func newProject(name: String, likeCurrent: Bool) {
        guard canSwitchProject else { lastError = "Shoot cards are being copied for \(settings.project.name): start another project once they are done."; return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        var p = Project()
        p.info = ProjectInfo(name: trimmed.isEmpty ? "Project" : trimmed, shootDay: "DAY01", operatorName: settings.project.operatorName,
                             cameraLetter: settings.project.cameraLetter, nextCounter: 1)
        if likeCurrent {
            p.preset = settings.preset
            p.destinationIDs = settings.currentProject.destinationIDs
        }
        settings.currentProject = p
        settings.preferences.currentProjectID = p.id
        relinkWaitingCards()
    }

    /// Cards waiting in OFFLOAD go to the open project's destinations.
    private func relinkWaitingCards() {
        let every = Set(settings.destinations(for: .offload).filter(\.receivesEveryCard).map(\.id))
        for i in sources.indices where sources[i].mode == .offload && !hasStarted(sources[i]) { sources[i].targets = every }
    }

    /// The open project's .arproj, selected in Finder (the projects folder if it has not been saved yet).
    func showProjectInFinder() {
        guard let f = settingsFolder else { return }
        let dir = AppSettings.projectsFolder(in: f)
        if let file = ProjectStore.file(for: settings.currentProject.id, named: settings.project.name, in: dir) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        }
    }

    /// A copy of the open project's file, with its destinations, wherever the operator wants it.
    func exportProject(to url: URL) {
        let file = ProjectFile(project: settings.currentProject, destinations: settings.destinations(for: .offload))
        if !AppSettings.write(file, to: url) { lastError = "\(url.lastPathComponent) could not be written." }
    }

    /// A double-clicked (or File › Open Project…) .arproj. One of this Mac's own projects is opened. One
    /// from elsewhere is imported into the projects, then opened: its destinations are matched to this
    /// Mac's (same destination, else same folder or cloud folder) and the others are added. A project
    /// this Mac has already, saved differently, asks first (`projectImport`).
    func openProjectFile(_ url: URL) {
        guard let f = settingsFolder else { return }
        guard let file = ProjectFile.read(url) else {
            lastError = "“\(url.lastPathComponent)” is not an AlphaReplica project, or it could not be read."
            return
        }
        let dir = AppSettings.projectsFolder(in: f)
        if url.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path {
            return openProject(file.project.id)
        }
        guard canSwitchProject || file.project.id == settings.currentProject.id && file.project == settings.currentProject else {
            lastError = "Shoot cards are being copied for \(settings.project.name): open “\(url.lastPathComponent)” once they are done."
            return
        }
        let mine = file.project.id == settings.currentProject.id ? settings.currentProject : AppSettings.readProject(file.project.id, in: f)
        if let mine {
            var incoming = file.project
            incoming.destinationIDs = adoptedDestinations(file).ids
            if incoming == mine { return openProject(mine.id) }
            projectImport = ProjectImport(file: file, fileName: url.lastPathComponent, existingName: mine.info.name)
            return
        }
        importProject(file, as: file.project)
    }

    /// The answer to `projectImport`: replace this Mac's project with the file's, or keep both (the file's
    /// becomes a new project with the same name, so its folders are the same).
    func resolveProjectImport(_ i: ProjectImport, replace: Bool) {
        projectImport = nil
        guard canSwitchProject else {
            lastError = "Shoot cards are being copied for \(settings.project.name): open “\(i.fileName)” once they are done."
            return
        }
        var p = i.file.project
        if !replace { p.id = UUID() }
        importProject(i.file, as: p)
    }

    private func importProject(_ file: ProjectFile, as project: Project) {
        let adopted = adoptedDestinations(file)
        var p = project
        p.destinationIDs = adopted.ids
        settings.destinations += adopted.added
        settings.currentProject = p
        settings.preferences.currentProjectID = p.id
        relinkWaitingCards()
        if !adopted.added.isEmpty {
            let clouds = adopted.added.contains(where: \.isCloud)
            lastError = "\(p.info.name) is now one of your projects. Destinations added from the file: "
                + adopted.added.map(\.name).joined(separator: ", ") + "."
                + (clouds ? " A cloud destination needs an account of the same name on this Mac (Settings › Cloud)." : "")
        }
    }

    /// The destinations a project file names, as this Mac knows them: the same destination, else one with
    /// the same folder (or cloud folder), else the file's own, added. Ids the file does not describe are dropped.
    private func adoptedDestinations(_ file: ProjectFile) -> (ids: [UUID], added: [DestinationConfig]) {
        var ids: [UUID] = [], added: [DestinationConfig] = []
        for id in file.project.destinationIDs {
            if settings.destinations.contains(where: { $0.id == id }) { ids.append(id); continue }
            guard let d = file.destinations.first(where: { $0.id == id }) else { continue }
            if let same = (settings.destinations + added).first(where: { Self.sameFolder($0, d) }) {
                if !ids.contains(same.id) { ids.append(same.id) }
            } else {
                added.append(d); ids.append(d.id)
            }
        }
        return (ids, added)
    }

    nonisolated static func sameFolder(_ a: DestinationConfig, _ b: DestinationConfig) -> Bool {
        if let ca = a.cloud, let cb = b.cloud { return ca.remote == cb.remote && ca.path == cb.path }
        return a.cloud == nil && b.cloud == nil && a.path == b.path
    }

    /// The configured destination a copied folder lives in, by name; else its folder name.
    func destinationName(forPath p: String) -> String {
        settings.destinations.first { p == $0.path || p.hasPrefix($0.path + "/") }?.name ?? URL(fileURLWithPath: p).lastPathComponent
    }

    func destination(_ id: UUID) -> DestinationConfig? { settings.destinations.first { $0.id == id } }

    func space(of d: DestinationConfig) -> (free: UInt64, total: UInt64)? { d.isCloud ? nil : VolumeSpace.query(d.url) }

    /// A cloud folder is not stat-able: it counts as online, and its upload says otherwise if it is not.
    func isOnline(_ d: DestinationConfig) -> Bool { d.isCloud || FileManager.default.fileExists(atPath: d.path) }

    /// Bytes queued or running towards a destination and not yet written.
    func queuedBytes(for d: DestinationConfig) -> UInt64 {
        jobs.filter { $0.isActive && $0.destinationIDs.contains(d.id) }.reduce(UInt64(0)) { acc, j in
            let total = j.progress?.totalBytes ?? (sources.first { $0.id == j.sourceID }?.usedBytes ?? 0)
            let idx = j.destinationIDs.firstIndex(of: d.id) ?? 0
            let done = j.phase == .copying ? (j.progress?.destinationBytes[safe: idx] ?? 0) : (j.state == .running ? total : 0)
            return acc + (total > done ? total - done : 0)
        }
    }

    // MARK: SMB

    /// Mount a share and add it as a destination (or the folder `subpath` inside it).
    func connectShare(_ urlString: String, user: String, password: String, subpath: String = "", toProject: Bool = true) async {
        // A password typed into the address (smb://user:pw@server/share) is used, then kept only in the keychain:
        // settings.json stores smb://server/share and the user name.
        let parts = SMBAddress.split(urlString)
        let u = user.isEmpty ? (parts.user ?? "") : user, p = password.isEmpty ? (parts.password ?? "") : password, s = parts.url
        do {
            let mount = try await Task.detached { try SMB.mount(s, user: u.isEmpty ? nil : u, password: p.isEmpty ? nil : p) }.value
            let folder = subpath.isEmpty ? mount : mount.appendingPathComponent(subpath, isDirectory: true)
            VolumeMonitor().refresh()
            addDestination(folder, kind: .nas, remoteURL: s, remoteUser: u.isEmpty ? nil : u, toProject: toProject)
        } catch {
            lastError = "\(error)"
        }
    }

    /// Mount again any share AlphaReplica mounted itself and that has gone away.
    func reconnectShares() {
        for d in settings.destinations where d.remoteURL != nil && !isOnline(d) {
            let url = d.remoteURL!, user = d.remoteUser
            Task.detached(priority: .utility) { _ = try? SMB.mount(url, user: user, password: nil) }
        }
    }

    // MARK: Folder rules

    private func rebuildFolderWatchers() {
        let folderRules = settings.rules.filter { $0.enabled && $0.folderPath != nil && !$0.destinationIDs.isEmpty }
        let ids = Set(folderRules.map(\.id))
        for id in watchers.keys where !ids.contains(id) { watchers[id] = nil; settle[id] = nil }
        for r in folderRules where watchers[r.id] == nil {
            guard case .folder(let path, let secs) = r.trigger, FileManager.default.fileExists(atPath: path) else { continue }
            settle[r.id] = SettleTracker(settle: TimeInterval(secs))
            let id = r.id
            watchers[r.id] = FolderWatcher(path: path) { [weak self] in Task { @MainActor in self?.folderChanged(id) } }
            folderChanged(id)
        }
        if settleTimer == nil && !folderRules.isEmpty {
            settleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.watchers.keys.forEach { self?.folderChanged($0) } }
            }
        }
    }

    /// Called on FSEvents and every 5 s while folder rules exist: start a job once the folder settles.
    private func folderChanged(_ ruleID: UUID) {
        guard let rule = settings.rules.first(where: { $0.id == ruleID }), case .folder(let path, _) = rule.trigger else { return }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        if jobs.contains(where: { $0.sourceID == url.path && $0.isActive }) { return }
        let listing = FolderWatcher.listing(url)
        guard settle[ruleID]?.observe(listing, at: Date()) == true else { return }
        settle[ruleID]?.reset()
        // Anything not sealed yet? (Cheap check: compare with the last sealed job's file count and bytes.)
        let total = listing.values.reduce(0, +)
        if let last = jobs.first(where: { $0.sourceID == url.path && $0.state == .sealed })?.result,
           last.fileCount == listing.count && last.byteCount == total { return }
        if !sources.contains(where: { $0.id == url.path }) {
            let info = CardDetector.detect(root: url)
            addSource(url: url, name: url.lastPathComponent, info: info, used: total, capacity: nil, ejectable: false, folder: true,
                      mode: .copy, targets: Set(rule.destinationIDs), ruleID: rule.id)
        }
        if let s = sources.first(where: { $0.id == url.path }) { enqueue(s); runNext() }
    }

    // MARK: Paths

    func context(for s: SourceItem) -> FolderTemplate.Context {
        let offload = s.mode == .offload
        return FolderTemplate.Context(project: offload ? settings.project.name : "", shootDay: offload ? settings.project.shootDay : "",
                                      shootDate: ShootDate.date(for: Date(), rolloverHour: settings.preset(for: s.mode).dayRolloverHour),
                                      media: s.info.media.rawValue, card: s.label, source: s.name, dit: author(for: s.mode) ?? "",
                                      counter: offload ? settings.project.nextCounter : 0)
    }

    func template(for mode: SourceMode) -> FolderTemplate {
        mode == .offload ? settings.preset.folderTemplate : settings.copyPreset.dataTemplate
    }

    /// Who signs: the project's DIT for shoot cards, the operator in the preferences for COPY (and TAPE).
    func author(for mode: SourceMode) -> String? {
        let n = mode == .offload ? settings.project.operatorName : settings.preferences.operatorName
        return n.isEmpty ? nil : n
    }

    func relativePath(for s: SourceItem) -> String {
        let p = template(for: s.mode).resolve(context(for: s))
        // The template dropped everything (e.g. a label ".."): fall back to the label as one safe folder name.
        return p.isEmpty ? FolderTemplate.safeComponent(s.label) : p
    }

    func templatePreview(_ mode: SourceMode) -> String {
        let sample = sources.first(where: { $0.id == selectedSourceID && $0.mode == mode }) ?? sources(in: mode).first
            ?? SourceItem(url: URL(fileURLWithPath: mode == .offload ? "/Volumes/A012_SXS" : "/Volumes/SHOOT_DRIVE"),
                          name: mode == .offload ? "A012_SXS" : "SHOOT_DRIVE", label: mode == .offload ? "A012_SXS" : "SHOOT_DRIVE",
                          info: CardInfo(kind: .sony, media: mode == .offload ? .camera : .data, formatDescription: "", clipCount: 0, reelName: nil),
                          usedBytes: 0, capacity: nil, isEjectable: true, isFolder: false, targets: [], mode: mode)
        return relativePath(for: sample) + "/"
    }

    // MARK: Transfers

    /// Sources with at least one destination and no finished or active job to the same destinations.
    func pendingSources(_ mode: SourceMode? = nil) -> [SourceItem] {
        sources.filter { s in
            (mode == nil || s.mode == mode) && !s.targets.isEmpty &&
            !jobs.contains { j in j.sourceID == s.id && (j.isActive || j.state == .sealed || j.state == .copied)
                && Set(j.destinationIDs + j.cloud.map(\.destinationID)).isSuperset(of: s.targets) }
        }
    }

    var isRunning: Bool { jobs.contains { $0.state == .running } }

    func jobs(in mode: SourceMode) -> [TransferJob] { jobs.filter { $0.mode == mode } }

    func startPending(_ mode: SourceMode) {
        for s in pendingSources(mode) { enqueue(s) }
        runNext()
    }

    private func enqueue(_ s: SourceItem) {
        let all = settings.destinations.filter { s.targets.contains($0.id) }
        guard !all.isEmpty else { return }
        let dests = all.filter { !$0.isCloud }
        let clouds = all.filter(\.isCloud)
        // Clouds get the first sealed drive copy; with no drive they would get the card itself, as ARRIRAW.
        if offloadsAsHDE(s) && dests.isEmpty {
            lastError = "\(s.label): the project offloads ARRIRAW as HDE, and the HDE is encoded onto a drive before it goes to the cloud. Link the card to a drive or folder too."
            return
        }
        let rel = relativePath(for: s)
        let preset = settings.preset(for: s.mode)
        var opts = preset.copyOptions(authors: author(for: s.mode).map { [$0] } ?? [])
        let rule = s.ruleID.flatMap { id in settings.rules.first { $0.id == id } }
        opts.incremental = rule?.incremental ?? (s.mode == .copy)
        // Cards: a read slower than 5 s per 16 MiB buffer counts against the card. Drives and shares
        // in COPY are slow for other reasons and are not judged.
        if s.mode == .offload && !s.isFolder { opts.slowReadSeconds = 5 }
        // The next files read while one is written: an image sequence no longer waits at every frame.
        opts.readAhead(from: s.url)
        var spec = CopyJobSpec(source: s.url, destinations: dests.map { $0.url.appendingPathComponent(rel, isDirectory: true) }, options: opts)
        // The same source to the same folders, left unfinished (stopped, failed, or cut short by a crash
        // or a power cut, in this session or an earlier one): the copy goes on from it. What it copied is
        // not read again, and what it read back is not read back again, as Resume and Try again do.
        var goesOn: String?
        if !offloadsAsHDE(s), !dests.isEmpty, let before = try? journal?.unfinishedJob(source: spec.source, destinations: spec.destinations),
           !jobs.contains(where: { $0.spec.id == before.spec.id && $0.isActive }) {
            spec.id = before.spec.id
            let df = DateFormatter(); df.dateFormat = "d MMM HH:mm"
            goesOn = "Goes on from the copy \(before.state == .failed ? "that failed" : "left unfinished") on \(df.string(from: before.updated)): "
                + "files already copied are not read again, files already read back are not read back again"
        }
        let job = TransferJob(sourceID: s.id, label: s.label, info: s.info, spec: spec, destinationIDs: dests.map(\.id), mode: s.mode, ruleID: s.ruleID)
        job.project = s.mode == .offload ? settings.project : nil
        job.preset = preset
        job.cardIdentity = s.identity
        job.hdeOffload = offloadsAsHDE(s)
        if s.mode == .offload, let day = template(for: s.mode).dayFolder(context(for: s)), rel.hasPrefix(day + "/") {
            job.dayFolders = dests.map { $0.url.appendingPathComponent(day, isDirectory: true) }
        }
        job.cloud = makeCloudJobs(for: s, destinations: clouds, options: opts, relativePath: rel)
        job.append((rule.map { "Rule “\($0.name)”: " } ?? "") + "\(s.url.path) → \(all.map(\.name).joined(separator: ", "))/\(rel)")
        if opts.incremental { job.append("Incremental: files already sealed on the destinations are kept as they are") }
        if let goesOn { job.append(goesOn) }
        if job.hdeOffload {
            job.append("ARRIRAW → HDE: encoded once from the card by ARRI's arrirawhde, to every destination at the same time; the destinations get the HDE only")
        }
        if !clouds.isEmpty && !dests.isEmpty {
            job.append("☁ \(clouds.map(\.name).joined(separator: ", ")): sent from the first sealed drive copy, beside the next cards")
        }
        jobs.insert(job, at: 0)
        selectedJobID = selectedJobID ?? job.id
        // Only clouds: nothing to wait for, the source itself is sent (hashed first).
        if dests.isEmpty {
            job.state = .running
            job.startedAt = Date()
            for c in job.cloud {
                c.spec = CloudStageSpec(source: s.url, target: c.target, options: c.options)
                c.state = .queued
            }
            runCloud()
        }
    }

    /// Starts what can start now. Automatic (`copiesAtOnce` 0): the speed of the destinations, and of
    /// the sources when there is a choice, is measured first (`SpeedProbe`, a few seconds, while nothing
    /// else uses them), then `ParallelPlanner` runs as many copies as the destinations take — one per
    /// source drive, one at a time on a drive that is slower with two writers. 1: one after the other.
    private func runNext() {
        guard !measuring else { return }
        let queued = Array(jobs.reversed().filter { j in                         // oldest first
            j.state == .queued && (j.waitsFor.isEmpty || !jobs.contains { $0.isActive && j.waitsFor.contains($0.spec.id) })
        })
        guard !queued.isEmpty else { return }
        let running = jobs.filter { $0.state == .running && !$0.spec.destinations.isEmpty }
        // Shares AlphaReplica mounted: make sure they are there before measuring or writing.
        for job in queued {
            for id in job.destinationIDs {
                if let d = destination(id), !isOnline(d), let r = d.remoteURL { _ = try? SMB.mount(r, user: d.remoteUser, password: nil) }
            }
            identifyDevices(job)
        }
        let limit = settings.copiesAtOnce
        if limit == 1 {
            if running.isEmpty { start(queued[0], rate: 0, beside: 0) }
            return
        }
        let runs = running.map { j in
            ParallelPlanner.Running(sourceDevice: j.sourceDevice ?? j.sourceID, destinations: j.destinationDevices, rate: currentRate(j))
        }
        let candidates = queued.map { j in
            ParallelPlanner.Candidate(id: j.id, sourceDevice: j.sourceDevice ?? j.sourceID, destinations: j.destinationDevices,
                                      sourceRate: readSpeeds[j.sourceID].flatMap { $0 > 0 ? $0 : nil })
        }
        let picks: [UUID]
        let capacities = effectiveCapacities(running: running)
        if limit == 0 {
            if measureIfNeeded(queued: queued, running: runs) { return }
            if tuner == nil { tuner = ConcurrencyTuner(start: 2, maximum: Self.automaticLimit) }
            picks = ParallelPlanner.pick(queued: candidates, running: runs, capacities: capacities, limit: tuner?.target ?? Self.automaticLimit)
        } else {
            picks = ParallelPlanner.pickFixed(queued: candidates, running: runs, limit: limit)
        }
        var beside = running.count
        for id in picks {
            guard let job = queued.first(where: { $0.id == id }), let c = candidates.first(where: { $0.id == id }) else { continue }
            start(job, rate: ParallelPlanner.expectedRate(c, capacities: capacities), beside: beside)
            beside += 1
        }
    }

    /// What a running copy sends now: its measured speed while it copies (what it was expected to send
    /// until it has one), half that once it only reads back.
    private func currentRate(_ j: TransferJob) -> Double {
        switch j.phase {
        case .scanning: return j.plannedRate
        case .copying: return j.rate(lane: 0) ?? j.plannedRate
        default: return j.plannedRate / 2
        }
    }

    /// The measured write speeds, raised where the copies running prove the measure low: when every
    /// copy to a destination reads as fast as its source allows, that destination is not what holds
    /// them back, so it has room for more than they send together.
    private func effectiveCapacities(running: [TransferJob]) -> [String: SpeedProbe.WriteSpeed] {
        var caps = writeSpeeds.mapValues(\.speed)
        // A copy whose source was never measured (it was running when the others were) counts for what
        // it sends; the verdict comes from those that were.
        var sent: [String: Double] = [:], heldBack: Set<String> = [], judged: Set<String> = []
        for j in running {
            for key in Set(j.destinationDevices) {
                guard j.phase == .copying, let r = j.rate(lane: 0) else { heldBack.insert(key); continue }
                sent[key, default: 0] += r
                guard let src = readSpeeds[j.sourceID], src > 0 else { continue }
                judged.insert(key)
                if r < src * 0.85 { heldBack.insert(key) }
            }
        }
        for (key, total) in sent where judged.contains(key) && !heldBack.contains(key) {
            guard var c = caps[key], c.single > 0, c.takesSeveral else { continue }
            c.parallel = max(c.parallel, total * 1.5)
            caps[key] = c
        }
        return caps
    }

    /// No more copies at once than this, measured or not.
    static let automaticLimit = 8

    /// Measured write speeds, per destination device, and when (measured again after half an hour,
    /// when nothing is writing there).
    private var writeSpeeds: [String: (speed: SpeedProbe.WriteSpeed, at: Date)] = [:]
    /// Measured read speeds per source (0: could not be measured).
    private var readSpeeds: [String: Double] = [:]
    private var measuring = false
    /// What the last speed check found, in words, shown above the transfers.
    @Published var speedCheck: String?

    private func identifyDevices(_ job: TransferJob) {
        guard job.sourceDevice == nil else { return }
        job.sourceDevice = SpeedProbe.deviceKey(job.spec.source)
        job.destinationDevices = zip(job.destinationIDs, job.spec.destinations).map { id, url in
            SpeedProbe.deviceKey(destination(id)?.url ?? Self.existingAncestor(url))
        }
    }

    nonisolated static func existingAncestor(_ url: URL) -> URL {
        var u = url
        while !FileManager.default.fileExists(atPath: u.path) && u.pathComponents.count > 1 { u = u.deletingLastPathComponent() }
        return u
    }

    /// Starts measuring what the planner needs and has not got: destinations nobody is writing to
    /// (never measured, or more than half an hour ago), and sources not read by a running copy.
    /// True while it measures: `runNext` is called again when it is done.
    private func measureIfNeeded(queued: [TransferJob], running: [ParallelPlanner.Running]) -> Bool {
        let busyDest = Set(running.flatMap(\.destinations)), busySource = Set(running.map(\.sourceDevice))
        var dests: [String: (url: URL, name: String)] = [:]
        for j in queued {
            for (key, id) in zip(j.destinationDevices, j.destinationIDs) where dests[key] == nil && !busyDest.contains(key) {
                if let w = writeSpeeds[key], Date().timeIntervalSince(w.at) < 1800 { continue }
                if let d = destination(id), isOnline(d) { dests[key] = (d.url, d.name) }
            }
        }
        // A source is worth measuring only when there is a choice to make.
        var sources: [String: (url: URL, name: String)] = [:]
        if queued.count > 1 || !running.isEmpty {
            for j in queued where readSpeeds[j.sourceID] == nil && !busySource.contains(j.sourceDevice ?? j.sourceID) {
                sources[j.sourceID] = (j.spec.source, j.label)
            }
        }
        guard !dests.isEmpty || !sources.isEmpty else { return false }
        measuring = true
        let names = dests.values.map(\.name).sorted() + sources.values.map(\.name).sorted()
        speedCheck = "Measuring the speed of \(names.joined(separator: ", "))…"
        let destList = Array(dests), sourceList = Array(sources)
        Task.detached(priority: .userInitiated) {
            // All at once: each source is its own drive, and a destination is measured with its writers together.
            let w = Locked<[String: SpeedProbe.WriteSpeed?]>([:]), r = Locked<[String: Double]>([:])
            let work: [@Sendable () -> Void] = destList.map { key, d in { let s = SpeedProbe.writeSpeed(d.url); w.mutate { $0[key] = s } } }
                + sourceList.map { id, s in { let v = SpeedProbe.readSpeed(s.url) ?? 0; r.mutate { $0[id] = v } } }
            DispatchQueue.concurrentPerform(iterations: work.count) { work[$0]() }
            let writes = w.get(), reads = r.get()
            await MainActor.run {
                let now = Date()
                for (key, s) in writes { self.writeSpeeds[key] = (s ?? SpeedProbe.WriteSpeed(single: 0, parallel: 0, streams: 1), now) }
                for (id, v) in reads { self.readSpeeds[id] = v }
                self.speedCheck = self.describeSpeeds(destinations: destList.map { ($0.key, $0.value.name) }, sources: sourceList.map { ($0.key, $0.value.name) })
                self.measuring = false
                self.runNext()
            }
        }
        return true
    }

    private func describeSpeeds(destinations: [(key: String, name: String)], sources: [(id: String, name: String)]) -> String {
        func mb(_ v: Double) -> String { "\(Int((v / 1e6).rounded())) MB/s" }
        var parts: [String] = []
        for (key, name) in destinations.sorted(by: { $0.name < $1.name }) {
            guard let s = writeSpeeds[key]?.speed, s.single > 0 else { parts.append("\(name): could not be measured, one copy at a time"); continue }
            parts.append(s.takesSeveral ? "\(name) takes \(mb(s.parallel)) with \(s.streams) copies (\(mb(s.single)) with one)"
                                        : "\(name) \(mb(s.single)), one copy at a time: slower with several (\(mb(s.parallel)) with \(s.streams))")
        }
        let rates = sources.compactMap { readSpeeds[$0.id] }.filter { $0 > 0 }
        if let lo = rates.min(), let hi = rates.max() {
            parts.append(rates.count == 1 ? "source \(mb(lo))" : "\(rates.count) sources \(mb(lo))–\(mb(hi))")
        }
        return parts.joined(separator: " · ")
    }

    private func start(_ job: TransferJob, rate: Double, beside: Int) {
        job.state = .running
        job.startedAt = Date()
        job.plannedRate = rate
        if beside > 0 {
            job.append("Started beside \(beside) other cop\(beside == 1 ? "y" : "ies")"
                       + (readSpeeds[job.sourceID].map { $0 > 0 ? " · the source reads \(Int(($0 / 1e6).rounded())) MB/s" : "" } ?? ""))
        }
        if selectedJobID == nil || jobs.first(where: { $0.id == selectedJobID })?.state != .running { selectedJobID = job.id }
        let engine: CopyRunner
        if job.hdeOffload {
            guard let tool = ARRIHDE.tool else {
                job.state = .interrupted
                job.append("ARRI's arrirawhde is not installed: copy it to /usr/local/bin (ARRIRAW HDE Transcoder, free from arri.com), then press Resume. Or turn off “Offload ARRIRAW as HDE” in the project.", .error)
                ended(job)
                return
            }
            engine = HDEOffloadEngine(tool: tool, isARRIRAW: ARRIHDE.isNewStyleARRIRAW)
        } else {
            engine = CopyEngine(journal: journal)
        }
        engines[job.id] = engine
        beginMeter(job, beside: beside)
        let spec = job.spec
        Task.detached(priority: .userInitiated) {
            let pending = Locked<CopyProgress?>(nil)
            let flush = { @Sendable in
                DispatchQueue.main.async { if let p = pending.take() { job.update(p); MainActor.assumeIsolated { self.meter(job, p) } } }
            }
            do {
                let r = try engine.run(spec) { e in
                    switch e {
                    case .progress(let p): pending.set(p); flush()
                    case .phase(let ph):
                        DispatchQueue.main.async {
                            job.phase = ph; if ph != .done { job.append(Self.phaseText(ph)) }
                            // Reading back writes nothing: room for another copy, perhaps.
                            if ph == .verifying { MainActor.assumeIsolated { self.runNext() } }
                        }
                    case .warning(let w): DispatchQueue.main.async { job.append(w, .warning) }
                    case .fileFailed(let d, let f): DispatchQueue.main.async { job.append("Destination \(d + 1): \(f)", .error) }
                    }
                }
                await MainActor.run { self.finish(job, result: r) }
            } catch {
                await MainActor.run {
                    if let why = job.putBackBecause {
                        self.engines[job.id] = nil
                        self.meters[job.mode]?.finish(job: job.id)
                        self.requeue(job, because: why)
                        return
                    }
                    job.state = .interrupted
                    job.append("\(error)", .error)
                    if case CopyError.sourceRead(let path, let detail) = error, detail.contains("attempts") {
                        var h = SourceHealth()
                        h.failedReads = [.init(path: path, offset: 0, detail: detail)]
                        self.noteSourceHealth(job, h)
                    }
                    Notifier.post(title: "\(job.label) stopped", body: "\(error)", failure: true, settings: self.settings.notifications)
                    self.ended(job)
                }
            }
        }
    }

    /// A copy stopped on purpose goes back in the queue as it is: started again, the journal skips
    /// what is already safe (as Resume does).
    private func requeue(_ job: TransferJob, because why: String) {
        let again = TransferJob(sourceID: job.sourceID, label: job.label, info: job.info, spec: job.spec,
                                destinationIDs: job.destinationIDs, mode: job.mode, ruleID: job.ruleID)
        again.cloud = job.cloud
        again.project = job.project
        again.preset = job.preset
        again.waitsFor = job.waitsFor
        again.dayFolders = job.dayFolders
        again.cardIdentity = job.cardIdentity
        again.hdeOffload = job.hdeOffload
        again.log = job.log
        again.append(why)
        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = again } else { jobs.insert(again, at: 0) }
        if selectedJobID == job.id { selectedJobID = again.id }
        runNext()
    }

    // MARK: Finding how many copies at once

    /// Automatic: how many copies at once, adjusted from what they do (nil when nothing runs).
    private var tuner: ConcurrencyTuner?
    /// What the tuner measured, in words, for the strip above the transfers.
    @Published var tuning: String?

    private func tune() {
        let copying = jobs.filter { $0.state == .running && !$0.spec.destinations.isEmpty }
        guard settings.copiesAtOnce == 0, !copying.isEmpty else {
            if copying.isEmpty && !jobs.contains(where: { $0.state == .queued }) { tuner = nil; tuning = nil }
            return
        }
        if tuner == nil { tuner = ConcurrencyTuner(start: max(2, copying.count), maximum: Self.automaticLimit) }
        let busy = Set(copying.map { $0.sourceDevice ?? $0.sourceID })
        let canGrow = jobs.contains { $0.state == .queued && !busy.contains($0.sourceDevice ?? $0.sourceID) }
        let bytes = meters.values.reduce(UInt64(0)) { $0 + $1.bytesDone }
        let decision = tuner!.observe(running: copying.count, canGrow: canGrow, bytes: bytes)
        let summary = tuner!.summary
        tuning = summary.isEmpty ? nil : "measured: " + summary
        switch decision {
        case .hold: break
        case .grow: runNext()
        case .shrink:
            // The copy started last that is still copying (never one reading back: that would be lost).
            // Never an HDE encode: it cannot go on from where it stopped, it would start again.
            guard let last = copying.filter({ !$0.hdeOffload && ($0.phase == .copying || $0.phase == .scanning) })
                    .max(by: { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }) else { return }
            let n = copying.count
            last.putBackBecause = "Put back in the queue: the destinations took more with \(n - 1) copies at once than with \(n) (\(summary)). It goes on from where it stopped."
            engines[last.id]?.cancel()
        }
    }

    /// A copy is over (sealed, failed or stopped): its engine goes, the next ones may start.
    private func ended(_ job: TransferJob) {
        engines[job.id] = nil
        meters[job.mode]?.finish(job: job.id)
        runNext()
    }

    // MARK: Speed chart

    private var meters: [SourceMode: ThroughputHistory] = [:]
    private var meterTicker: Timer?
    private var replanCountdown = 15
    /// The speed of every copy running at once, per tab, for the chart above the transfers.
    @Published var throughput: [SourceMode: ThroughputHistory] = [:]

    private func beginMeter(_ job: TransferJob, beside: Int) {
        let others = jobs.filter { $0.id != job.id && $0.mode == job.mode && $0.state == .running && !$0.spec.destinations.isEmpty }
        var m = meters[job.mode] ?? ThroughputHistory()
        m.begin(job: job.id, label: job.label, othersRunning: others.count)
        // What the batch's destinations were measured to take, all writers together.
        let keys = Set((others + [job]).flatMap(\.destinationDevices))
        let caps = keys.compactMap { writeSpeeds[$0]?.speed.capacity }.filter { $0 > 0 }
        m.capacity = caps.isEmpty ? nil : caps.reduce(0, +)
        meters[job.mode] = m
        throughput = meters
        guard meterTicker == nil else { return }
        meterTicker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickMeters() }
        }
    }

    private func meter(_ job: TransferJob, _ p: CopyProgress) { meters[job.mode]?.update(job: job.id, p) }

    private func tickMeters() {
        for mode in SourceMode.allCases where meters[mode] != nil {
            meters[mode]?.tick(running: jobs.filter { $0.mode == mode && $0.state == .running && !$0.spec.destinations.isEmpty }.count)
        }
        if throughput != meters { throughput = meters }
        tune()
        // Every 15 s, with copies waiting: what runs may leave room the measure did not show.
        replanCountdown -= 1
        if replanCountdown <= 0 {
            replanCountdown = 15
            if jobs.contains(where: { $0.state == .queued }) { runNext() }
        }
        if !jobs.contains(where: { $0.state == .running }) { meterTicker?.invalidate(); meterTicker = nil }
    }

    nonisolated static func phaseText(_ p: CopyPhase) -> String {
        switch p {
        case .scanning: "Scanning the source"
        case .copying: "Copying and hashing"
        case .verifying: "Reading every copy back"
        case .rereadingSource: "Re-reading the source"
        case .healing: "Copying mismatched files again"
        case .sealing: "Writing ASC MHL"
        case .done: "Done"
        }
    }

    private func finish(_ job: TransferJob, result r: CopyResult) {
        job.result = r
        noteSourceHealth(job, r.sourceHealth)
        job.progress?.phase = .done
        job.state = r.isSealed ? .sealed : r.destinations.allSatisfy({ $0.state != .failed }) ? .copied : .failed
        let secs = r.finished.timeIntervalSince(r.started)
        let unchanged = r.destinations.first?.unchanged ?? 0
        if let t = r.transcoder, let card = r.sourceByteCount, card > 0 {
            let saved = 100 - Int((Double(r.byteCount) / Double(card) * 100).rounded())
            job.append("HDE (\(t)): \(r.transcoded.count) ARRIRAW clip\(r.transcoded.count == 1 ? "" : "s") encoded once · card \(ByteCount.format(card)) → \(ByteCount.format(r.byteCount)) on each destination (−\(saved) %)")
            if r.isSealed { job.append("The ARRIRAW now exists only on the card: keep it until the HDE has passed QC.", .warning) }
        }
        let earlier = r.destinations.map(\.verifiedEarlier).max() ?? 0
        if earlier > 0 {
            job.append("\(earlier) file\(earlier == 1 ? "" : "s") read back by the run before and untouched since \(earlier == 1 ? "was" : "were") not read back again")
        }
        job.append("\(job.state == .sealed ? "Sealed" : job.state == .copied ? "Copied (size only)" : "Not sealed") · \(r.fileCount) files"
                   + (unchanged > 0 ? " (\(unchanged) already sealed)" : "") + " · \(ByteCount.format(r.byteCount)) · \(String(format: "%.0f", secs)) s",
                   job.state == .failed ? .error : .info)
        if job.state == .failed {
            let failed = Set(r.destinations.flatMap { $0.failures.map(\.path) }).count
            job.append("Try again copies the \(failed == 1 ? "file" : "\(failed) files") that failed and reads back only what was not verified; the other files are not read again.", .warning)
        }

        var certPath: String?
        if job.preset.writeCertificate {
            let number = String(format: "%04d", settings.nextReportNumber)
            settings.nextReportNumber += 1
            let project = certificateProject(for: job)
            let cert = Certificate(result: r, options: job.spec.options, project: project, card: job.label, info: job.info,
                                   reportNumber: number)
            let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
            let folder = reportsFolder.appendingPathComponent(df.string(from: Date()))
            // Shoot cards get a picture report, read from the sealed copy (never the card).
            let sealedCopy = r.destinations.first { $0.state == .sealed }?.url
            let clipPaths = job.mode == .offload && job.preset.pictureReport && sealedCopy != nil
                ? ClipAnalyzer.clipList(paths: Array(r.sourceHashes.keys)) : []
            if !clipPaths.isEmpty, let copy = sealedCopy {
                job.append("Building the picture report (\(clipPaths.count) clip\(clipPaths.count == 1 ? "" : "s"))")
                let historyID = job.id
                job.reportBuilding = (0, clipPaths.count)
                Task.detached(priority: .utility) {
                    var c = cert
                    let n = clipPaths.count
                    c.clips = clipPaths.enumerated().map { k, p in
                        let info = ClipAnalyzer.analyze(p, in: copy)
                        DispatchQueue.main.async { job.reportBuilding = (k + 1, n) }
                        return info
                    }
                    let written = Result { try c.write(to: folder) }
                    await MainActor.run { job.reportBuilding = nil; self.certificateWritten(job, written, historyID: historyID) }
                }
            } else {
                let w = Result { try cert.write(to: folder) }
                certificateWritten(job, w, historyID: nil)
                certPath = job.certificate?.path
            }
        }
        history.insert(HistoryEntry(id: job.id, date: Date(), project: job.project?.name ?? "",
                                    shootDay: job.project?.shootDay ?? "",
                                    card: job.label, files: r.fileCount, bytes: r.byteCount, sealed: r.isSealed,
                                    destinations: r.destinations.map(\.url.path), states: r.destinations.map(\.state.rawValue),
                                    certificate: certPath, mode: job.mode), at: 0)
        saveHistory()
        let ok = job.state == .sealed
        Notifier.post(title: ok ? "\(job.label) sealed" : "\(job.label) needs attention",
                      body: ok ? "\(r.fileCount) files verified on \(r.destinations.map { destinationName(forPath: $0.url.path) }.joined(separator: " + "))."
                               : "Open AlphaReplica to see what failed.",
                      failure: !ok, settings: settings.notifications)

        releaseCloudJobs(of: job, result: r)
        engines[job.id] = nil
        meters[job.mode]?.finish(job: job.id)
        let rule = job.ruleID.flatMap { id in settings.rules.first { $0.id == id } }
        let wantsEject = rule?.ejectWhenSealed ?? (job.mode == .offload && job.preset.ejectWhenSealed)
        if ok, wantsEject, let s = sources.first(where: { $0.id == job.sourceID }), s.isEjectable, !isBeingRead(s) {
            eject(s, force: true)
        }
        runNext()
    }

    private func certificateWritten(_ job: TransferJob, _ w: Result<Certificate.Written, Error>, historyID: UUID?) {
        switch w {
        case .success(let out):
            job.certificate = out.pdf
            job.append("Certificate: \(out.pdf?.lastPathComponent ?? "")")
            if let pdf = out.pdf { copyReportToDayFolders(job, pdf) }
            if let id = historyID, let i = history.firstIndex(where: { $0.id == id }) {
                history[i].certificate = out.pdf?.path
                saveHistory()
            }
        case .failure(let e):
            job.append("Could not write the certificate: \(e)", .error)
        }
    }

    /// A copy of the report in each destination's shoot-day folder, so it travels with the rushes.
    /// Only where the card's copy is good; a destination gone offline is skipped, never re-created.
    private func copyReportToDayFolders(_ job: TransferJob, _ pdf: URL) {
        guard let r = job.result, !job.dayFolders.isEmpty else { return }
        let folders = zip(job.dayFolders, r.destinations).filter { $0.1.state != .failed }.map(\.0)
        guard !folders.isEmpty else { return }
        Task.detached(priority: .utility) {
            let done = folders.map { f in (f, Result { try ReportCopy.place(pdf, in: f) }) }
            await MainActor.run {
                for (folder, outcome) in done {
                    let shown = self.destinationName(forPath: folder.path) + " › " + folder.lastPathComponent
                    switch outcome {
                    case .success(.written(let u)): job.append("Report copied to \(shown)/\(u.lastPathComponent)")
                    case .success(.alreadyThere(let u)): job.append("Report already in \(shown)/\(u.lastPathComponent)")
                    case .failure(let e): job.append("Could not copy the report to \(shown): \(e)", .warning)
                    }
                }
            }
        }
    }

    // MARK: ARRIRAW → HDE

    /// The project offloads ARRIRAW as HDE and this source is a card of ARRIRAW clips (new style, the only ones the transcoder takes).
    func offloadsAsHDE(_ s: SourceItem) -> Bool {
        s.mode == .offload && settings.preset.hdeOffload && s.info.kind == .arri && s.info.formatDescription == "ARRI · MXF ARRIRAW"
    }

    /// A sealed ARRIRAW card (new-style MXF) can be encoded to HDE with ARRI's transcoder.
    func canCreateHDE(_ job: TransferJob) -> Bool {
        job.mode == .offload && job.state == .sealed && job.hde == nil && !job.hdeOffload &&
        (job.result?.sourceHashes.keys.contains { ARRIHDE.isNewStyleARRIRAW(($0 as NSString).lastPathComponent) } ?? false)
    }

    /// Encode once, from the sealed RAID copy, into `<card>_HDE` beside it; then copy that
    /// folder to the job's other destinations with the normal engine (read-back, seal).
    /// The ARRIRAW originals are never touched: ARRI recommends keeping them until the HDE passed QC.
    func createHDE(_ job: TransferJob) {
        guard let r = job.result, let first = r.destinations.first(where: { $0.state == .sealed }) else { return }
        guard ARRIHDE.tool != nil else {
            lastError = "ARRI's arrirawhde is not installed. Copy it to /usr/local/bin (download: ARRIRAW HDE Transcoder, arri.com)."
            return
        }
        let input = first.url
        let output = input.deletingLastPathComponent().appendingPathComponent(input.lastPathComponent + "_HDE", isDirectory: true)
        if FileManager.default.fileExists(atPath: output.path) {
            lastError = "\(output.lastPathComponent) already exists. Each HDE encode gives new checksums, so AlphaReplica never encodes into an existing folder."
            return
        }
        job.hde = "running"
        job.append("HDE: encoding \(input.path) → \(output.lastPathComponent) (arrirawhde, ASC MHL xxh128)")
        let others = zip(job.destinationIDs, r.destinations).filter { $0.1.url != input }.map { ($0.0, $0.1.url) }
        let opts = job.spec.options
        Task.detached(priority: .userInitiated) {
            let res = ARRIHDE.encode(input: input, output: output) { line in
                if line.lowercased().contains("encod") || line.lowercased().contains("error") {
                    DispatchQueue.main.async { job.append("HDE: \(line)") }
                }
            }
            await MainActor.run {
                guard res.ok else {
                    job.hde = "failed"
                    if res.blockedByGatekeeper {
                        job.append("HDE: macOS blocked arrirawhde, a downloaded program it has not approved yet (“\(ARRIHDE.tool?.path ?? "/usr/local/bin/arrirawhde")”). If it came from ARRI, open System Settings › Privacy & Security, click Open Anyway next to arrirawhde, then press Create HDE again.", .error)
                    } else {
                        job.append("HDE failed (exit \(res.exitCode)): \(res.output.suffix(300))", .error)
                    }
                    return
                }
                job.hde = "done"
                job.append("HDE: \(output.path) written, report \(res.report.lastPathComponent)")
                // Copy the HDE folder to the other destinations, verified and sealed like any card.
                guard !others.isEmpty else { return }
                let spec = CopyJobSpec(source: output,
                                       destinations: others.map { $0.1.deletingLastPathComponent().appendingPathComponent(output.lastPathComponent, isDirectory: true) },
                                       options: opts)
                let info = CardInfo(kind: .arri, media: .camera, formatDescription: "ARRI · MXF HDE", clipCount: job.info.clipCount, reelName: nil)
                let copy = TransferJob(sourceID: output.path, label: job.label + "_HDE", info: info, spec: spec,
                                       destinationIDs: others.map(\.0), mode: .offload)
                copy.project = job.project
                copy.preset = job.preset
                copy.append("HDE copy: \(output.path) → \(others.map { self.destinationName(forPath: $0.1.path) }.joined(separator: ", "))")
                self.jobs.insert(copy, at: 0)
                self.runNext()
            }
        }
    }

    func stop() {
        for e in engines.values { e.cancel() }
        stopCloud()
        for j in jobs where j.state == .queued { j.state = .interrupted; j.append("Not started", .warning) }
    }

    /// Stops these copies only (journal ids), queued or running.
    func stop(jobs ids: Set<UUID>) {
        for j in jobs where ids.contains(j.spec.id) {
            if j.state == .queued { j.state = .interrupted; j.append("Not started", .warning) } else { engines[j.id]?.cancel() }
        }
    }

    /// Copies were queued from elsewhere (a batch).
    func resumeQueue() { runNext() }

    /// A copy reads from this source: its own, or a batch's from inside it.
    private func isBeingRead(_ s: SourceItem) -> Bool {
        jobs.contains { j in
            j.isActive && (j.sourceID == s.id || j.spec.allSources.contains { $0.path == s.url.path || $0.path.hasPrefix(s.url.path + "/") })
        }
    }

    /// What a certificate names: the card's project, or for COPY only the operator who signs.
    func certificateProject(for job: TransferJob) -> ProjectInfo {
        job.project ?? ProjectInfo(name: "", shootDay: "", operatorName: settings.preferences.operatorName, cameraLetter: "", nextCounter: 0)
    }

    /// A copy that ended not sealed can be run again: what failed is copied again (a file cut short goes
    /// on from where it stopped), only what no run verified is read back, then the destination is sealed.
    func canTryAgain(_ job: TransferJob) -> Bool {
        job.state == .failed && !job.spec.destinations.isEmpty && !jobs.contains { $0.spec.id == job.spec.id && $0.isActive }
    }

    /// Run an interrupted or failed job again: the journal skips what is already safe.
    func resume(_ job: TransferJob) {
        // Sent only to clouds: its uploads resume (what they sent is read back, not sent again).
        if job.spec.destinations.isEmpty {
            for c in job.cloud where !c.isActive && !c.isDone { resumeCloud(c) }
            return
        }
        let again = TransferJob(sourceID: job.sourceID, label: job.label, info: job.info, spec: job.spec,
                                destinationIDs: job.destinationIDs, mode: job.mode, ruleID: job.ruleID)
        again.cloud = job.cloud
        again.project = job.project
        again.preset = job.preset
        again.hdeOffload = job.hdeOffload
        again.dayFolders = job.dayFolders
        again.cardIdentity = job.cardIdentity
        again.append(job.hdeOffload ? "Starting the HDE encode again (an encode cannot resume: each one gives new checksums)"
                     : job.state == .failed ? "Trying again job \(job.spec.id.uuidString): what failed is copied again, what was verified is not read again"
                     : "Resuming job \(job.spec.id.uuidString)")
        jobs.removeAll { $0.id == job.id }
        jobs.insert(again, at: 0)
        runNext()
    }

    func clearFinished(_ mode: SourceMode) {
        refreshBatches()                     // how they ended is written before they go
        jobs.removeAll { !$0.isActive && !$0.cloud.contains(where: \.isActive) && $0.mode == mode }
    }

    // MARK: Eject

    /// Safe to eject: sealed on every drive it is linked to. Its cloud copies are sent from a sealed
    /// drive copy, not from the card; a card linked only to clouds is safe once they are sealed or verified.
    func isSealed(_ s: SourceItem) -> Bool {
        let mine = jobs.filter { $0.sourceID == s.id }
        let sealed = mine.filter { $0.state == .sealed }.flatMap(\.destinationIDs)
        let cloudDone = mine.flatMap(\.cloud).filter(\.isDone).map(\.destinationID)
        let clouds = Set(settings.destinations.filter(\.isCloud).map(\.id))
        let drives = s.targets.subtracting(clouds)
        if drives.isEmpty { return !s.targets.isEmpty && s.targets.isSubset(of: Set(cloudDone)) }
        return drives.isSubset(of: Set(sealed))
    }

    // MARK: Failing cards

    private func unreadableCardsChanged(_ cards: [UnreadableCard]) {
        let new = cards.filter { c in !unreadableCards.contains { $0.bsdName == c.bsdName } }
        unreadableCards = cards
        for c in new {
            let known = c.sd.flatMap { failingCards.match(CardIdentity(sd: $0)) }
            Notifier.post(title: "A card cannot be read",
                          body: known != nil ? "\(c.mediaName): it was recorded as failing. Do not format it."
                                             : "\(c.mediaName) (\(ByteCount.format(c.size))): macOS has not been able to mount it. If it holds rushes, do not format it.",
                          failure: true, settings: settings.notifications)
        }
    }

    /// What is known against this card: recorded failing or worn, by this copy or an earlier one.
    func failingRecord(for s: SourceItem) -> FailingCards.Entry? {
        s.identity.flatMap { failingCards.match($0) }
    }

    /// A card that read badly is said loudly and remembered, so nobody formats it and records on it again.
    func noteSourceHealth(_ job: TransferJob, _ h: SourceHealth) {
        guard h.verdict != .good else { return }
        let failing = h.verdict == .unreliable
        let what = job.mode == .offload ? "card" : "source drive"
        job.append(failing ? "THE \(what.uppercased()) IS FAILING: do not format or reuse it. Files that read differently twice were set aside: keep it until they are recovered."
                           : "The \(what) is wearing out (retries or very slow reads), though every file read the same twice: retire it.",
                   failing ? .error : .warning)
        if let id = job.cardIdentity, id.isKnown {
            failingCards.record(.init(label: job.label, identity: id, verdict: h.verdict, findings: h.findings))
            job.append("Recorded as \(failing ? "failing" : "worn"): \(id). AlphaReplica will warn if this card is inserted again.")
        }
        Notifier.post(title: "\(job.label): \(what) \(failing ? "failing" : "wearing out")",
                      body: (h.findings.first ?? "") + (failing ? " Do not format or reuse it." : " Retire it."),
                      failure: true, settings: settings.notifications)
    }

    func status(of s: SourceItem) -> (String, Pill.Style) {
        let mine = jobs.filter { $0.sourceID == s.id }
        if mine.contains(where: { $0.state == .running }) {
            let ph = mine.first { $0.state == .running }?.phase
            return (ph == .verifying || ph == .healing ? "Verifying" : ph == .sealing ? "Sealing" : "Copying", .warn)
        }
        if mine.contains(where: { $0.state == .queued }) { return ("Queued", .neutral) }
        if let known = failingRecord(for: s) {
            let sealed = isSealed(s)
            return known.verdict == .unreliable ? (sealed ? "Sealed · failing card" : "Failing card", .error)
                                                : (sealed ? "Sealed · worn card" : "Worn card", .warn)
        }
        if isSealed(s) {
            if let up = mine.flatMap(\.cloud).first(where: { $0.state == .running }), let p = up.progress, p.totalBytes > 0 {
                return ("Sealed · ☁ \(Int(Double(p.bytes) / Double(p.totalBytes) * 100)) %", .ok)
            }
            return ("Sealed", .ok)
        }
        if mine.contains(where: { $0.state == .failed || $0.state == .interrupted }) { return ("Attention", .error) }
        if mine.contains(where: { $0.state == .copied }) { return ("Copied", .neutral) }
        if s.ruleID != nil { return ("Watch", .accent) }
        return (s.targets.isEmpty ? "No destination" : "Ready", .neutral)
    }

    func requestEject(_ s: SourceItem) {
        if isBeingRead(s) {
            lastError = "\(s.label) is still being copied. Stop the transfer first."
            return
        }
        if isSealed(s) { eject(s, force: true) } else { ejectWarning = s }
    }

    func eject(_ s: SourceItem, force: Bool) {
        do {
            try VolumeMonitor.eject(s.url)
            sources.removeAll { $0.id == s.id }
        } catch {
            lastError = "Could not eject \(s.name): \(error.localizedDescription)"
        }
    }

    // MARK: Rules

    func saveRule(_ r: WatchRule) {
        if let i = settings.rules.firstIndex(where: { $0.id == r.id }) { settings.rules[i] = r } else { settings.rules.append(r) }
        // A drive rule applies to a matching drive that is already plugged in.
        for v in volumes where !sources.contains(where: { $0.url.path == v.url.path }) && !isDestinationHost(v) && !v.isInternal {
            let info = CardDetector.detect(root: v.url, volumeName: v.name)
            if r.matches(volumeName: v.name, info: info) { volumeDetected(v, info: info, justMounted: false) }
        }
    }

    func deleteRule(_ r: WatchRule) { settings.rules.removeAll { $0.id == r.id } }

    // MARK: History

    private var historyURL: URL { AppSettings.folder.appendingPathComponent("history.json") }

    private func loadHistory() {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: historyURL), let h = try? d.decode([HistoryEntry].self, from: data) { history = h }
    }

    func saveHistory() {
        guard persist else { return }
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = .prettyPrinted
        try? FileManager.default.createDirectory(at: AppSettings.folder, withIntermediateDirectories: true)
        try? e.encode(Array(history.prefix(5000))).write(to: historyURL, options: .atomic)
    }

    // MARK: Totals

    var sealedToday: Int {
        let cal = Calendar.current
        return history.filter { $0.sealed && cal.isDateInToday($0.date) }.count
    }

    var bytesInFlight: UInt64 {
        jobs.filter(\.isActive).reduce(UInt64(0)) { acc, job in
            acc + (job.progress?.totalBytes ?? (sources.first { $0.id == job.sourceID }?.usedBytes ?? 0))
        }
    }
}

final class Locked<T>: @unchecked Sendable {
    private var v: T
    private let l = NSLock()
    init(_ v: T) { self.v = v }
    func set(_ n: T) { l.lock(); v = n; l.unlock() }
    func get() -> T { l.lock(); defer { l.unlock() }; return v }
    /// Replace the value and return the previous one, atomically.
    func exchange(_ n: T) -> T { l.lock(); defer { l.unlock() }; let old = v; v = n; return old }
    /// Change the value in place, atomically.
    func mutate(_ f: (inout T) -> Void) { l.lock(); defer { l.unlock() }; f(&v) }
}

extension Locked where T == CopyProgress? {
    func take() -> CopyProgress? { exchange(nil) }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
