import Foundation
import Security

/// A camera maker's own tool that AlphaReplica finds, installs and checks (Settings › RAW tools).
public struct VendorTool: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let vendor: String
    public let formats: String
    public let downloadPage: URL
    /// The executable's file name.
    public let executable: String
    /// A copy AlphaReplica installs must carry a Developer ID signature of this team. nil: AlphaReplica
    /// does not install this tool itself (the vendor's own installer does).
    public let teamID: String?
}

/// Installing the camera makers' tools and plugins from what the user downloaded, with checks.
///
/// A vendor tool goes to `~/Library/Application Support/AlphaReplica/Tools/<id>/` only when its
/// executable is validly signed with the vendor's own Developer ID (team pinned below), and starts.
/// A plugin (a folder with plugin.json, docs/plugins.md) goes to the Plugins folder once its manifest
/// and executable pass the same rules the app applies when it loads plugins.
public enum MediaTools {
    public static let arri = VendorTool(
        id: "art-cmd", name: "ARRI Reference Tool CMD", vendor: "ARRI", formats: "ARRIRAW, HDE, ARRICORE",
        downloadPage: URL(string: "https://www.arri.com/en/learn-help/learn-help-camera-system/tools/arri-reference-tool")!,
        executable: "art-cmd", teamID: "34E6756YB7")
    public static let red = VendorTool(
        id: "redline", name: "REDline, part of REDCINE-X PRO", vendor: "RED", formats: "R3D",
        downloadPage: URL(string: "https://www.red.com/downloads")!, executable: "REDline", teamID: nil)
    public static let brawSDKPage = URL(string: "https://www.blackmagicdesign.com/developer/products/braw/sdk-and-software")!
    /// Where the Blackmagic RAW SDK installer puts the SDK (Plugins/braw/build.sh uses it).
    public static let brawSDK = URL(fileURLWithPath: "/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac", isDirectory: true)

    /// The tools AlphaReplica installs itself.
    public static let installable: [VendorTool] = [arri]

    public static var toolsFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaReplica/Tools", isDirectory: true)
    }

    // MARK: Finding

    /// The executable of a tool installed by AlphaReplica: Tools/<id>/bin/<exe> or Tools/<id>/<exe>.
    public static func installedExecutable(_ tool: VendorTool, in folder: URL = toolsFolder) -> URL? {
        let base = folder.appendingPathComponent(tool.id, isDirectory: true)
        return [base.appendingPathComponent("bin").appendingPathComponent(tool.executable), base.appendingPathComponent(tool.executable)]
            .first(where: isPlainExecutable)
    }

    /// Vendor tools dropped into the Plugins folder by hand. They are not plugins (no plugin.json), so
    /// the app does not use them there; Settings › RAW tools offers to install them.
    public static func strays(in pluginFolder: URL = MediaProviders.pluginFolder) -> [(tool: VendorTool, folder: URL)] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: pluginFolder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        var out: [(VendorTool, URL)] = []
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard !FileManager.default.fileExists(atPath: dir.appendingPathComponent("plugin.json").path) else { continue }
            for tool in installable where find(tool.executable, in: dir, maxDepth: 3) != nil { out.append((tool, dir)) }
        }
        return out
    }

    /// A regular, executable file named `name` at most `maxDepth` folders below `root`. Links are not
    /// followed and app bundles are not entered.
    static func find(_ name: String, in root: URL, maxDepth: Int = 4) -> URL? {
        if isPlainExecutable(root.appendingPathComponent(name)) { return root.appendingPathComponent(name) }
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var found: [URL] = []
        while let u = e.nextObject() as? URL {
            if e.level > maxDepth { e.skipDescendants(); continue }
            if u.lastPathComponent == name, isPlainExecutable(u) { found.append(u) }
        }
        // The shallowest one (bin/art-cmd before some copy deep inside documentation).
        return found.min { $0.pathComponents.count < $1.pathComponents.count }
    }

    /// A plugin folder (with plugin.json) at most `maxDepth` folders below `root`, `root` included.
    static func findPlugin(in root: URL, maxDepth: Int = 3) -> URL? {
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("plugin.json").path) { return root }
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        while let u = e.nextObject() as? URL {
            if e.level > maxDepth { e.skipDescendants(); continue }
            if u.lastPathComponent == "plugin.json" { return u.deletingLastPathComponent() }
        }
        return nil
    }

    static func isPlainExecutable(_ u: URL) -> Bool {
        var st = stat()
        guard lstat(u.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return FileManager.default.isExecutableFile(atPath: u.path)
    }

    // MARK: Checking

    /// What a code signature says.
    public struct Signature: Sendable, Equatable {
        public var valid = false
        /// Signed with an Apple-issued Developer ID Application certificate.
        public var developerID = false
        public var teamID: String?
        /// The certificate's name, e.g. "Developer ID Application: Arnold & Richter Cine Technik … (34E6756YB7)".
        public var signer: String?
        public init(valid: Bool = false, developerID: Bool = false, teamID: String? = nil, signer: String? = nil) {
            self.valid = valid; self.developerID = developerID; self.teamID = teamID; self.signer = signer
        }

        /// "Arnold & Richter Cine Technik GmbH & Co. Betriebs KG" out of the certificate's name.
        public var organisation: String? {
            guard var s = signer else { return nil }
            if let colon = s.range(of: ": ") { s = String(s[colon.upperBound...]) }
            if let paren = s.range(of: " (", options: .backwards) { s = String(s[..<paren.lowerBound]) }
            return s
        }
    }

    public static func signature(of url: URL) -> Signature {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return Signature() }
        var s = Signature()
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        s.valid = SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
        var info: CFDictionary?
        if SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
           let d = info as? [String: Any] {
            s.teamID = d[kSecCodeInfoTeamIdentifier as String] as? String
            if let leaf = (d[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first {
                s.signer = SecCertificateCopySubjectSummary(leaf) as String?
            }
        }
        var req: SecRequirement?
        let developerID = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        if s.valid, SecRequirementCreateWithString(developerID as CFString, [], &req) == errSecSuccess, let req {
            s.developerID = SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess
        }
        return s
    }

    /// Why `sig` is not good enough for `tool`, or nil when it is.
    static func refusal(_ sig: Signature, for tool: VendorTool) -> String? {
        guard let team = tool.teamID else { return nil }
        if !sig.valid { return "its signature is missing or broken" }
        if !sig.developerID || sig.teamID != team {
            return "it is not signed by \(tool.vendor) (\(sig.organisation ?? sig.signer ?? "no Developer ID"))"
        }
        return nil
    }

    /// The version a tool reports, e.g. "1.1.1" from art-cmd's "artcmd: 1.1.1".
    public static func version(of exe: URL) -> String? {
        let (rc, out) = Tool.run(exe, ["--version"], timeout: 30)
        guard rc == 0 else { return nil }
        return parseVersion(String(decoding: out, as: UTF8.self))
    }

    static func parseVersion(_ text: String) -> String? {
        guard let first = text.split(whereSeparator: \.isNewline).first else { return nil }
        var line = String(first)
        if let colon = line.firstIndex(of: ":") { line = String(line[line.index(after: colon)...]) }
        let v = line.trimmingCharacters(in: .whitespaces)
        return v.isEmpty || v.count > 40 ? nil : v
    }

    // MARK: Installing

    public struct InstallError: Error, CustomStringConvertible, Sendable {
        public let description: String
        init(_ d: String) { description = d }
    }

    public struct Installed: Sendable {
        public enum Kind: Sendable, Equatable { case tool(id: String), plugin(id: String) }
        public var kind: Kind
        public var name: String
        public var version: String?
        public var signature: Signature
        public var location: URL
    }

    /// Install what the user downloaded: a disk image (.dmg), a .zip, a .tar(.gz) or a folder, holding
    /// a vendor tool AlphaReplica knows or a plugin. Nothing is changed unless every check passes; a
    /// copy already installed is replaced only by one that passed them. A copy found in the Plugins
    /// folder is moved out of it once installed.
    public static func install(from source: URL, toolsFolder: URL = toolsFolder, pluginFolder: URL = MediaProviders.pluginFolder,
                               checkSignature: (URL) -> Signature = signature(of:), runs: Bool = true,
                               discard: (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws -> Installed {
        let fm = FileManager.default
        let label = "“\(source.lastPathComponent)”"
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir) else { throw InstallError("\(label) cannot be found.") }
        let work = fm.temporaryDirectory.appendingPathComponent("replica-install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        var mounted: DiskImage.Attached?
        defer { if let m = mounted { DiskImage.detach(m) } }

        let name = source.lastPathComponent.lowercased()
        let ext = source.pathExtension.lowercased()
        let root: URL
        if ext == "pkg" || ext == "mpkg" {
            throw InstallError("\(label) is an installer: open it to install. REDCINE-X PRO is installed this way, and AlphaReplica then finds REDline by itself.")
        } else if ext == "app" {
            throw InstallError("\(label) is an application: put it in Applications. AlphaReplica finds REDline inside REDCINE-X PRO by itself.")
        } else if isDir.boolValue {
            root = source
        } else if ext == "dmg" {
            let mnt = work.appendingPathComponent("volume", isDirectory: true)
            try fm.createDirectory(at: mnt, withIntermediateDirectories: true)
            do { mounted = try DiskImage.attachReadOnly(source, at: mnt) }
            catch { throw InstallError("The disk image \(label) could not be opened: \(error)") }
            root = mnt
        } else if ext == "zip" {
            let x = work.appendingPathComponent("unpacked", isDirectory: true)
            let (rc, out) = Tool.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", source.path, x.path], timeout: 600)
            guard rc == 0 else { throw InstallError("\(label) could not be unpacked: \(lastLine(out))") }
            root = x
        } else if ["tar", "tgz", "tbz", "txz"].contains(ext) || name.hasSuffix(".tar.gz") || name.hasSuffix(".tar.bz2") || name.hasSuffix(".tar.xz") {
            let x = work.appendingPathComponent("unpacked", isDirectory: true)
            try fm.createDirectory(at: x, withIntermediateDirectories: true)
            // bsdtar refuses absolute paths and ".." in an archive unless told otherwise (-P).
            let (rc, out) = Tool.run(URL(fileURLWithPath: "/usr/bin/tar"), ["-xf", source.path, "-C", x.path], timeout: 600)
            guard rc == 0 else { throw InstallError("\(label) could not be unpacked: \(lastLine(out))") }
            root = x
        } else {
            throw InstallError("AlphaReplica installs what the camera makers ship: a disk image (.dmg), a .zip, a .tar.gz or a folder. \(label) is none of these.")
        }

        for tool in installable {
            if let exe = find(tool.executable, in: root) {
                return try installTool(tool, exe: exe, label: label, toolsFolder: toolsFolder, pluginFolder: pluginFolder,
                                       work: work, checkSignature: checkSignature, runs: runs, discard: discard)
            }
        }
        if let dir = findPlugin(in: root) {
            return try installPlugin(dir, label: label, pluginFolder: pluginFolder, work: work, checkSignature: checkSignature)
        }
        if find("REDline", in: root) != nil || name.contains("redcine") {
            throw InstallError("REDline comes with REDCINE-X PRO: install it with RED's own installer, and AlphaReplica then finds REDline by itself.")
        }
        throw InstallError("Nothing AlphaReplica can install was found in \(label). It installs ARRI Reference Tool CMD and plugins (a folder with a plugin.json).")
    }

    static func installTool(_ tool: VendorTool, exe: URL, label: String, toolsFolder: URL, pluginFolder: URL, work: URL,
                            checkSignature: (URL) -> Signature, runs: Bool, discard: (URL) -> Void) throws -> Installed {
        let fm = FileManager.default
        if let why = refusal(checkSignature(exe), for: tool) {
            throw InstallError("\(tool.executable) in \(label) was not installed: \(why). Download it again from \(tool.vendor)'s site.")
        }
        // The package: the folder holding bin/ (and the lib/ the tool loads), or the executable's own folder.
        let parent = exe.deletingLastPathComponent()
        let inBin = parent.lastPathComponent == "bin"
        let package = inBin ? parent.deletingLastPathComponent() : parent
        let relative = inBin ? "bin/\(tool.executable)" : tool.executable

        let staged = work.appendingPathComponent("staged-\(tool.id)", isDirectory: true)
        do { try fm.copyItem(at: package, to: staged) } catch { throw InstallError("\(label) could not be copied: \(error.localizedDescription)") }
        // What will run is the copy: check it again, and that it starts.
        let stagedExe = staged.appendingPathComponent(relative)
        let sig = checkSignature(stagedExe)
        if let why = refusal(sig, for: tool) { throw InstallError("The copy of \(tool.executable) was not installed: \(why).") }
        if tool.teamID != nil {
            // The libraries and plugins it loads must come from the same maker, and no link may lead out of the package.
            for f in machOFiles(in: staged) where f.path != stagedExe.path {
                if let why = refusal(checkSignature(f), for: tool) {
                    let name = String(f.path.dropFirst(staged.path.count + 1))
                    throw InstallError("\(tool.name) in \(label) was not installed: \(name): \(why). Download it again from \(tool.vendor)'s site.")
                }
            }
            if let link = linkLeaving(staged) {
                throw InstallError("\(tool.name) in \(label) was not installed: \(link) points outside the package.")
            }
            // Every file is now known to be the maker's: the copy leaves quarantine, as an installer's files do.
            // A quarantined library is checked online the first time it loads, and a Mac that cannot reach
            // Apple then refuses it ("code signature … not valid for use in process").
            clearQuarantine(in: staged)
        }
        var version: String?
        if runs {
            let (rc, out) = Tool.run(stagedExe, ["--version"], timeout: 60)
            guard rc == 0 else { throw InstallError("\(tool.executable) did not start on this Mac: \(lastLine(out))") }
            version = parseVersion(String(decoding: out, as: UTF8.self))
        }
        try fm.createDirectory(at: toolsFolder, withIntermediateDirectories: true)
        let final = toolsFolder.appendingPathComponent(tool.id, isDirectory: true)
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        do { try fm.moveItem(at: staged, to: final) } catch { throw InstallError("\(tool.name) could not be put in place: \(error.localizedDescription)") }
        // A copy that sat in the Plugins folder, where the app does not use it, leaves it.
        let plugins = pluginFolder.resolvingSymlinksInPath().path + "/"
        if package.resolvingSymlinksInPath().path.hasPrefix(plugins) { discard(package) }
        return Installed(kind: .tool(id: tool.id), name: tool.name, version: version, signature: sig,
                         location: final.appendingPathComponent(relative))
    }

    struct Manifest: Decodable { var id: String; var name: String; var extensions: [String]; var executable: String; var `protocol`: Int? }

    static func installPlugin(_ dir: URL, label: String, pluginFolder: URL, work: URL, checkSignature: (URL) -> Signature) throws -> Installed {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("plugin.json")),
              let m = try? JSONDecoder().decode(Manifest.self, from: data) else {
            throw InstallError("The plugin.json in \(label) cannot be read (docs/plugins.md describes it).")
        }
        guard (m.protocol ?? 1) == 1 else { throw InstallError("The plugin “\(m.name)” needs a newer AlphaReplica (plugin protocol \(m.protocol ?? 0)).") }
        guard isPlainName(m.id) else { throw InstallError("The plugin's id “\(m.id)” must be a plain name (letters, digits, . - _).") }
        guard !m.extensions.isEmpty else { throw InstallError("The plugin “\(m.name)” names no file extension it reads.") }
        if case .failure(let why) = ExternalPlugin.executable(named: m.executable, in: dir) {
            throw InstallError("The plugin “\(m.name)” was not installed: \(why).")
        }
        let final = pluginFolder.appendingPathComponent(m.id, isDirectory: true)
        let exe = final.appendingPathComponent(m.executable)
        if dir.resolvingSymlinksInPath().path == final.resolvingSymlinksInPath().path {
            return Installed(kind: .plugin(id: m.id), name: m.name, version: nil, signature: checkSignature(exe), location: exe)
        }
        let staged = work.appendingPathComponent("staged-plugin", isDirectory: true)
        do { try fm.copyItem(at: dir, to: staged) } catch { throw InstallError("\(label) could not be copied: \(error.localizedDescription)") }
        if case .failure(let why) = ExternalPlugin.executable(named: m.executable, in: staged) {
            throw InstallError("The copy of the plugin “\(m.name)” was not installed: \(why).")
        }
        try fm.createDirectory(at: pluginFolder, withIntermediateDirectories: true)
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        do { try fm.moveItem(at: staged, to: final) } catch { throw InstallError("The plugin could not be put in place: \(error.localizedDescription)") }
        return Installed(kind: .plugin(id: m.id), name: m.name, version: nil, signature: checkSignature(exe), location: exe)
    }

    static func isPlainName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && !s.hasPrefix(".")
            && s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "._-".unicodeScalars.contains($0) }
    }

    /// Moves an installed tool to the Trash.
    public static func remove(_ tool: VendorTool, from folder: URL = toolsFolder) throws {
        let u = folder.appendingPathComponent(tool.id, isDirectory: true)
        guard FileManager.default.fileExists(atPath: u.path) else { return }
        try FileManager.default.trashItem(at: u, resultingItemURL: nil)
    }

    /// Moves an installed plugin's folder to the Trash.
    public static func removePlugin(id: String, from pluginFolder: URL = MediaProviders.pluginFolder) throws {
        guard isPlainName(id) else { return }
        let u = pluginFolder.appendingPathComponent(id, isDirectory: true)
        guard FileManager.default.fileExists(atPath: u.path) else { return }
        try FileManager.default.trashItem(at: u, resultingItemURL: nil)
    }

    /// The last line a tool printed. A long one keeps its start and its end, where dyld says why.
    static func lastLine(_ out: Data) -> String {
        let lines = String(decoding: out, as: UTF8.self).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let last = lines.last else { return "no message" }
        return last.count <= 400 ? last : "\(last.prefix(150)) … \(last.suffix(250))"
    }

    /// Every Mach-O file under `dir`, told by its first bytes; links are not followed.
    static func machOFiles(in dir: URL) -> [URL] {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        return e.compactMap { $0 as? URL }.filter { u in
            guard (try? u.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let h = try? FileHandle(forReadingFrom: u) else { return false }
            defer { try? h.close() }
            let b = [UInt8]((try? h.read(upToCount: 8)) ?? Data())
            guard b.count >= 4 else { return false }
            switch (b[0], b[1], b[2], b[3]) {
            case (0xCF, 0xFA, 0xED, 0xFE), (0xCE, 0xFA, 0xED, 0xFE), (0xFE, 0xED, 0xFA, 0xCF), (0xFE, 0xED, 0xFA, 0xCE): return true
            // A universal binary; a Java class shares its magic but has a version past 40 where the architecture count is.
            case (0xCA, 0xFE, 0xBA, 0xBE): return b.count == 8 && b[4] == 0 && b[5] == 0 && b[6] == 0 && b[7] < 40
            default: return false
            }
        }
    }

    /// The first link under `dir` that leads outside it (relative to `dir`), or nil.
    static func linkLeaving(_ dir: URL) -> String? {
        let root = dir.resolvingSymlinksInPath().path + "/"
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return nil }
        for case let u as URL in e where (try? u.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            if !u.resolvingSymlinksInPath().path.hasPrefix(root) { return String(u.path.dropFirst(dir.path.count + 1)) }
        }
        return nil
    }

    /// Removes the quarantine flag from `dir` and everything in it (links themselves, not what they point to).
    static func clearQuarantine(in dir: URL) {
        removexattr(dir.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard let e = FileManager.default.enumerator(atPath: dir.path) else { return }
        for case let rel as String in e { removexattr(dir.appendingPathComponent(rel).path, "com.apple.quarantine", XATTR_NOFOLLOW) }
    }

    // MARK: Trying a clip

    /// What a tool made of one clip: Settings › RAW tools › Test with a clip.
    public struct ClipTest: Sendable {
        public var info: ClipInfo?
        public var still: Data?
        /// Every value the tool reported (art-cmd's metadata columns), to check the names AlphaReplica reads.
        public var reported: [(key: String, value: String)] = []
        public var problem: String?
        public var seconds: Double = 0
    }

    public static func test(_ provider: MediaProvider, clip: URL) -> ClipTest {
        let start = Date()
        var t = ClipTest()
        if let arri = provider as? ARRIReferenceToolProvider {
            guard ARRIReferenceToolProvider.isARRIClip(clip) else {
                t.problem = "“\(clip.lastPathComponent)” is not named like an ARRI clip (A_0001C001_250101_120000_a1B2C.mxf, A001C001_250101_R1AB.mxf, or .ari/.arx), so AlphaReplica does not hand it to art-cmd."
                return t
            }
            let (columns, log) = arri.exportedColumns(clip)
            t.reported = columns.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
            if columns.isEmpty { t.problem = "art-cmd exported no metadata: \(log)" }
        }
        if let sony = provider as? SonyRAWViewerProvider {
            t.reported = sony.metadata(clip)
            if t.reported.isEmpty {
                t.problem = "RAW Viewer reported nothing for this clip."
            } else if let codec = t.reported.first(where: { $0.key == "Video Codec" })?.value, !codec.hasPrefix("X-OCN") {
                t.problem = "This clip is \(codec), not X-OCN: AlphaReplica reads it with ffmpeg and uses RAW Viewer only for X-OCN."
                t.seconds = Date().timeIntervalSince(start)
                return t
            }
        }
        guard provider.extensions.contains(clip.pathExtension.lowercased()) else {
            t.problem = "\(provider.name) does not read .\(clip.pathExtension) files."
            return t
        }
        t.info = provider.probe(clip)
        if t.info == nil, t.problem == nil { t.problem = "\(provider.name) could not read this clip." }
        let info = t.info ?? ClipInfo(path: clip.lastPathComponent, size: 0)
        let at = min(1, max(0, (info.duration ?? 2) / 2))
        t.still = provider.still(clip, at: at, info: info, maxEdge: 960)
        if t.still == nil, t.problem == nil { t.problem = "\(provider.name) read the clip but gave no picture." }
        t.seconds = Date().timeIntervalSince(start)
        return t
    }
}

/// Disk images through `diskutil image`: hdiutil is deprecated (macOS 27 warns on every call), and
/// `diskutil image attach` exists since macOS 13, `create` since macOS 14, AlphaReplica's minimum.
enum DiskImage {
    static let diskutil = URL(fileURLWithPath: "/usr/sbin/diskutil")

    struct Attached {
        let mountPoint: URL
        /// The image's whole device (disk11), to eject it when its volume will not unmount.
        let device: String?
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Mounts a disk image read-only at `mountPoint`, hidden from the Finder.
    static func attachReadOnly(_ image: URL, at mountPoint: URL) throws -> Attached {
        let (rc, out) = Tool.run(diskutil, ["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", mountPoint.path, "--plist", image.path],
                                 timeout: 300)
        guard rc == 0 else { throw Failure(description: MediaTools.lastLine(out)) }
        return Attached(mountPoint: mountPoint, device: wholeDevice(in: out))
    }

    /// Ejects the image; a volume something still holds open is forced off first.
    static func detach(_ a: Attached) {
        if Tool.run(diskutil, ["eject", a.mountPoint.path]).0 == 0 { return }
        _ = Tool.run(diskutil, ["unmount", "force", a.mountPoint.path])
        if let d = a.device { _ = Tool.run(diskutil, ["eject", d]) }
    }

    /// The first `diskN` in the plist `attach --plist` prints (stderr shares the pipe, so the plist is cut out).
    static func wholeDevice(in out: Data) -> String? {
        let text = String(decoding: out, as: UTF8.self)
        guard let start = text.range(of: "<?xml"), let end = text.range(of: "</plist>", range: start.upperBound..<text.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: Data(text[start.lowerBound..<end.upperBound].utf8), format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]]
        else { return nil }
        return entities.compactMap { $0["dev-entry"] as? String }.first { $0.range(of: #"^disk[0-9]+$"#, options: .regularExpression) != nil }
    }
}
