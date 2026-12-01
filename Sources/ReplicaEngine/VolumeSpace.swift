import Foundation

/// Free and total space of the volume holding `url` — one answer for the
/// engine's space check and the UI.
///
/// `volumeAvailableCapacityForImportantUsage` is the right figure on APFS (it
/// counts purgeable space) but SMB shares report **0** for it — a 293 TB NAS
/// with 109 TB free read "0 B free". So: that key when it is positive, else
/// `volumeAvailableCapacity`, else `statfs` (what `df` shows).
public enum VolumeSpace {
    public static func query(_ url: URL) -> (free: UInt64, total: UInt64)? {
        // Standardised first: removing the last component of a path ending in ".." adds another
        // "..", and the walk up never ended (a crafted tape path hung the session here).
        var probe = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: probe.path) && probe.path != "/" {
            let up = probe.deletingLastPathComponent().standardizedFileURL
            if up.path == probe.path { break }
            probe = up
        }
        let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
                                                    .volumeTotalCapacityKey])
        var s = statfs()
        let haveStatfs = statfs(probe.path, &s) == 0
        let statFree = haveStatfs ? UInt64(s.f_bavail) * UInt64(s.f_bsize) : 0
        let statTotal = haveStatfs ? UInt64(s.f_blocks) * UInt64(s.f_bsize) : 0

        let total = v?.volumeTotalCapacity.map { UInt64($0) }.flatMap { $0 > 0 ? $0 : nil } ?? statTotal
        let free: UInt64
        if let i = v?.volumeAvailableCapacityForImportantUsage, i > 0 { free = UInt64(i) }
        else if let a = v?.volumeAvailableCapacity, a > 0 { free = UInt64(a) }
        else { free = statFree }
        guard total > 0 || free > 0 else { return nil }
        return (free, total)
    }
}
