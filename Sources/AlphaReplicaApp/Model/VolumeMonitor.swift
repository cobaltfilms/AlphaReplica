import Foundation
import AppKit
import DiskArbitration
import ReplicaKit

/// A mounted volume as AlphaReplica sees it.
struct MountedVolume: Identifiable, Equatable {
    var id: String { url.path }
    var url: URL
    var name: String
    var total: UInt64
    var available: UInt64
    var isRemovable: Bool
    var isEjectable: Bool
    var isInternal: Bool
    var isNetwork: Bool
    var format: String
    var used: UInt64 { total > available ? total - available : 0 }
}

/// Watches mounts and unmounts (NSWorkspace) and lists user-visible volumes.
final class VolumeMonitor {
    var onChange: (([MountedVolume]) -> Void)?
    private var observers: [NSObjectProtocol] = []

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
        }
        refresh()
    }

    func refresh() {
        let vols = Self.list()
        onChange?(vols)
    }

    static func list() -> [MountedVolume] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeIsRemovableKey,
                                      .volumeIsEjectableKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeLocalizedFormatDescriptionKey,
                                      .volumeIsRootFileSystemKey, .volumeIsBrowsableKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { u in
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.volumeIsRootFileSystem != true, v.volumeIsBrowsable != false else { return nil }
            // Skip system/support volumes that are not media (Preboot, Recovery, Time Machine snapshots…).
            if u.path.hasPrefix("/System/") || u.path.hasPrefix("/private/") { return nil }
            return MountedVolume(url: u, name: v.volumeName ?? u.lastPathComponent,
                                 total: UInt64(v.volumeTotalCapacity ?? 0), available: UInt64(v.volumeAvailableCapacity ?? 0),
                                 isRemovable: v.volumeIsRemovable ?? false, isEjectable: v.volumeIsEjectable ?? false,
                                 isInternal: v.volumeIsInternal ?? false, isNetwork: !(v.volumeIsLocal ?? true),
                                 format: v.volumeLocalizedFormatDescription ?? "")
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func eject(_ url: URL) throws {
        try NSWorkspace.shared.unmountAndEjectDevice(at: url)
    }
}

// MARK: - Cards macOS could not mount


/// A card in a reader with no volume macOS could mount: blank, formatted for another device, or
/// failing. The SD card of December 2026 looked like this: macOS found no file system on it because
/// the reads at insertion timed out, so it never appeared as a volume.
struct UnreadableCard: Identifiable, Equatable {
    var id: String { bsdName }
    let bsdName: String
    let size: UInt64
    let mediaName: String
    let sd: CardIdentity.SD?
    let since: Date
}

/// Watches removable disks (DiskArbitration) and lists the ones still without a mounted volume a
/// few seconds after they appeared.
final class UnreadableCardMonitor {
    var onChange: (([UnreadableCard]) -> Void)?
    private var session: DASession?
    private var present: [String: (size: UInt64, name: String, since: Date)] = [:]
    private(set) var cards: [UnreadableCard] = []
    /// How long macOS gets to mount a card before it is listed: a card unplugged without ejecting is
    /// checked (fsck) before it mounts, which can take a while on a large one.
    var grace: TimeInterval = 45

    func start() {
        guard session == nil, let s = DASessionCreate(kCFAllocatorDefault) else { return }
        session = s
        let match = [kDADiskDescriptionMediaWholeKey as String: true, kDADiskDescriptionMediaRemovableKey as String: true] as CFDictionary
        let me = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(s, match, { disk, ctx in
            guard let ctx else { return }
            Unmanaged<UnreadableCardMonitor>.fromOpaque(ctx).takeUnretainedValue().appeared(disk)
        }, me)
        DARegisterDiskDisappearedCallback(s, match, { disk, ctx in
            guard let ctx else { return }
            Unmanaged<UnreadableCardMonitor>.fromOpaque(ctx).takeUnretainedValue().disappeared(disk)
        }, me)
        DASessionScheduleWithRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }

    private func appeared(_ disk: DADisk) {
        guard let bsd = DADiskGetBSDName(disk).map({ String(cString: $0) }),
              let d = DADiskCopyDescription(disk) as? [String: Any] else { return }
        // Disk images are not cards.
        if (d[kDADiskDescriptionDeviceProtocolKey as String] as? String) == "Disk Image" { return }
        if (d[kDADiskDescriptionDeviceModelKey as String] as? String)?.contains("Disk Image") == true { return }
        let size = (d[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value ?? 0
        guard size > 0 else { return }                                    // an empty reader
        let name = (d[kDADiskDescriptionMediaNameKey as String] as? String) ?? (d[kDADiskDescriptionDeviceModelKey as String] as? String) ?? "Card"
        present[bsd] = (size, name, Date())
        DispatchQueue.main.asyncAfter(deadline: .now() + grace) { [weak self] in self?.recheck() }
    }

    private func disappeared(_ disk: DADisk) {
        guard let bsd = DADiskGetBSDName(disk).map({ String(cString: $0) }) else { return }
        present[bsd] = nil
        recheck()
    }

    /// Lists the cards that still have no mounted volume (called again on every mount and unmount).
    func recheck() {
        let mounted = Self.mountedDevices()
        let now = Date()
        let list = present.filter { bsd, p in
            now.timeIntervalSince(p.since) >= grace - 0.5 && !mounted.contains { $0 == bsd || $0.hasPrefix(bsd + "s") }
        }.map { bsd, p in
            cards.first { $0.bsdName == bsd } ?? UnreadableCard(bsdName: bsd, size: p.size, mediaName: p.name,
                                                                sd: CardIdentity.sdCard(bsdName: bsd), since: p.since)
        }.sorted { $0.bsdName < $1.bsdName }
        if list != cards { cards = list; onChange?(list) }
    }

    /// BSD names behind mounted file systems (disk4s1…).
    static func mountedDevices() -> [String] {
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&buf, MNT_NOWAIT)
        guard n > 0, let buf else { return [] }
        return (0..<Int(n)).compactMap { i -> String? in
            var m = buf[i].f_mntfromname
            let dev = withUnsafePointer(to: &m) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            return dev.hasPrefix("/dev/") ? String(dev.dropFirst(5)) : nil
        }
    }
}
