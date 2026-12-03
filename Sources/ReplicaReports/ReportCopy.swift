import Foundation

/// A copy of a report beside the rushes, in a destination's shoot-day folder.
public enum ReportCopy {
    public enum Outcome: Equatable, Sendable {
        case written(URL)
        /// The same report is there already (the card was offloaded again).
        case alreadyThere(URL)
    }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// Writes `file` into `folder`, which must exist: a destination that went offline is not
    /// re-created on the startup disk under /Volumes. Never replaces a different file: the name
    /// gets " 2", " 3"… The copy is written atomically and read back.
    public static func place(_ file: URL, in folder: URL) throws -> Outcome {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure(description: "\(folder.path) is not there (destination offline?)")
        }
        let data = try Data(contentsOf: file)
        let base = file.deletingPathExtension().lastPathComponent, ext = file.pathExtension
        for n in 1...99 {
            let name = n == 1 ? file.lastPathComponent : "\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)")
            let target = folder.appendingPathComponent(name)
            if fm.fileExists(atPath: target.path) {
                if (try? Data(contentsOf: target)) == data { return .alreadyThere(target) }
                continue
            }
            try data.write(to: target, options: .atomic)
            guard (try? Data(contentsOf: target)) == data else {
                throw Failure(description: "\(target.path) does not read back as written")
            }
            return .written(target)
        }
        throw Failure(description: "too many reports named \(file.lastPathComponent) in \(folder.path)")
    }
}
