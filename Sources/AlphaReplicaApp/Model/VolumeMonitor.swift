import Foundation
import AppKit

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
