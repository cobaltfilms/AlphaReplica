import Foundation

/// Building AlphaReplica's Blackmagic RAW plugin on the user's Mac (RAW tools › Build the plugin).
///
/// The plugin's source (Plugins/braw, MIT) ships inside the app. Blackmagic's SDK may not be
/// redistributed by a GPL project, so the user installs it (free, from Blackmagic) and AlphaReplica
/// compiles the plugin against it with Apple's compiler, puts the SDK's framework beside it, checks it
/// reads Blackmagic's sample clip, and installs it in the Plugins folder.
public enum BRAWPlugin {
    /// Blackmagic Design's Developer ID team: the framework the plugin loads must carry it.
    public static let blackmagicTeam = "9ZGFBWLSYP"

    public static func framework(in sdk: URL = MediaTools.brawSDK) -> URL {
        sdk.appendingPathComponent("Libraries/BlackmagicRawAPI.framework", isDirectory: true)
    }

    /// The headers, the dispatch source and the framework of the Blackmagic RAW SDK.
    public static func sdkInstalled(_ sdk: URL = MediaTools.brawSDK) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: sdk.appendingPathComponent("Include/BlackmagicRawAPI.h").path)
            && fm.fileExists(atPath: sdk.appendingPathComponent("Include/BlackmagicRawAPIDispatch.cpp").path)
            && fm.fileExists(atPath: framework(in: sdk).path)
    }

    /// "6.0", from the SDK framework's Info.plist.
    public static func sdkVersion(_ sdk: URL = MediaTools.brawSDK) -> String? {
        let plist = framework(in: sdk).appendingPathComponent("Versions/Current/Resources/Info.plist")
        guard let d = NSDictionary(contentsOf: plist) else { return nil }
        return d["CFBundleShortVersionString"] as? String
    }

    /// Blackmagic's sample clip, installed with the SDK (…/Blackmagic RAW SDK/Media/sample.braw).
    public static func sample(_ sdk: URL = MediaTools.brawSDK) -> URL {
        sdk.deletingLastPathComponent().appendingPathComponent("Media/sample.braw")
    }

    /// Apple's compiler: Xcode or its command line tools. `xcode-select -p` first, so that asking does
    /// not pop up Apple's "install the command line tools" dialog by itself.
    public static func compilerAvailable() -> Bool {
        guard Tool.run(URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"], timeout: 10).0 == 0 else { return false }
        return Tool.run(URL(fileURLWithPath: "/usr/bin/xcrun"), ["--find", "clang++"], timeout: 30).0 == 0
    }

    /// Opens Apple's installer for the command line tools.
    public static func installCompiler() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["--install"]
        try? p.run()
    }

    /// The plugin's source inside the app (make-app.sh copies Plugins/braw there); for a development
    /// build run from the repository, Plugins/braw in the current folder.
    public static var bundledSource: URL? {
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("Plugins/braw", isDirectory: true),
                          URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Plugins/braw", isDirectory: true)]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("main.mm").path) }
    }

    /// Compile, check and install. Nothing is installed unless the plugin reads the sample clip
    /// (or, without it, starts).
    public static func build(source: URL, sdk: URL = MediaTools.brawSDK, pluginFolder: URL = MediaProviders.pluginFolder,
                             checkFramework: (URL) -> MediaTools.Signature = MediaTools.signature(of:)) throws -> MediaTools.Installed {
        typealias Failure = MediaTools.InstallError
        let fm = FileManager.default
        guard sdkInstalled(sdk) else {
            throw Failure("The Blackmagic RAW SDK is not installed in \(sdk.deletingLastPathComponent().path). Install it with Blackmagic's installer, then build again.")
        }
        let fw = checkFramework(framework(in: sdk))
        guard fw.valid, fw.developerID, fw.teamID == blackmagicTeam else {
            throw Failure("The Blackmagic RAW framework in the SDK is not signed by Blackmagic Design (\(fw.organisation ?? "no Developer ID")): the plugin was not built. Install the SDK again from Blackmagic's site.")
        }
        guard compilerAvailable() else {
            throw Failure("Apple's command line tools are not installed: AlphaReplica needs them to build the plugin.")
        }
        let main = source.appendingPathComponent("main.mm"), manifest = source.appendingPathComponent("plugin.json")
        guard fm.fileExists(atPath: main.path), fm.fileExists(atPath: manifest.path) else {
            throw Failure("This copy of AlphaReplica has no plugin source to build.")
        }

        let work = fm.temporaryDirectory.appendingPathComponent("replica-braw-\(UUID().uuidString)", isDirectory: true)
        let out = work.appendingPathComponent("braw", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let exe = out.appendingPathComponent("braw-replica")
        let include = sdk.appendingPathComponent("Include")
        func compile(_ extra: [String]) -> (Int32, String) {
            let (rc, log) = Tool.run(URL(fileURLWithPath: "/usr/bin/xcrun"),
                                     ["clang++", "-std=c++17", "-fobjc-arc", "-O2", "-arch", "arm64", "-arch", "x86_64"] + extra
                                     + ["-I", include.path, main.path, include.appendingPathComponent("BlackmagicRawAPIDispatch.cpp").path,
                                        "-framework", "Foundation", "-framework", "CoreGraphics", "-framework", "ImageIO", "-framework", "CoreFoundation",
                                        "-o", exe.path], timeout: 600)
            return (rc, String(decoding: log, as: UTF8.self))
        }
        var (rc, log) = compile([])
        // Command line tools updated over an older install can keep a stale, nearly empty
        // CommandLineTools/usr/include/c++/v1, which clang then takes for the C++ library: "'atomic'
        // file not found" (Paul, 2026-12-09, with SDK 6.1). The macOS SDK has the real one.
        if rc != 0, let headers = Self.standardLibraryHeaders(), Self.missesStandardHeader(log) {
            (rc, log) = compile(["-nostdinc++", "-isystem", headers.path])
        }
        guard rc == 0 else { throw Failure("The plugin did not build: \(compilerProblem(log))") }

        try fm.copyItem(at: manifest, to: out.appendingPathComponent("plugin.json"))
        let licence = source.appendingPathComponent("LICENSE")
        if fm.fileExists(atPath: licence.path) { try fm.copyItem(at: licence, to: out.appendingPathComponent("LICENSE")) }
        // The framework beside the plugin, so it keeps working if the SDK moves or is updated.
        try fm.copyItem(at: sdk.appendingPathComponent("Libraries", isDirectory: true), to: out.appendingPathComponent("Libraries", isDirectory: true))

        let clip = sample(sdk)
        if fm.fileExists(atPath: clip.path) {
            let (prc, json) = Tool.run(exe, ["probe", clip.path], timeout: 60)
            let read = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
            guard prc == 0, (read?["width"] as? Int ?? 0) > 0 else {
                throw Failure("The plugin was built but could not read Blackmagic's sample clip: \(MediaTools.lastLine(json))")
            }
        } else {
            // No sample: it must at least start and load the framework (no arguments: usage, exit 1).
            let (src, said) = Tool.run(exe, [], timeout: 30)
            guard src == 1, String(decoding: said, as: UTF8.self).contains("usage") else {
                throw Failure("The plugin was built but does not start: \(MediaTools.lastLine(said))")
            }
        }
        var installed = try MediaTools.install(from: out, pluginFolder: pluginFolder)
        installed.version = sdkVersion(sdk).map { "built with Blackmagic RAW SDK \($0)" }
        return installed
    }

    /// The C++ standard library headers of the macOS SDK in use (`xcrun --show-sdk-path`).
    static func standardLibraryHeaders() -> URL? {
        let (rc, out) = Tool.run(URL(fileURLWithPath: "/usr/bin/xcrun"), ["--show-sdk-path"], timeout: 30)
        let path = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard rc == 0, !path.isEmpty else { return nil }
        let v1 = URL(fileURLWithPath: path).appendingPathComponent("usr/include/c++/v1", isDirectory: true)
        return FileManager.default.fileExists(atPath: v1.appendingPathComponent("atomic").path) ? v1 : nil
    }

    /// A standard C++ header (`<atomic>`, `<vector>`…: no extension) that the compiler could not find.
    static func missesStandardHeader(_ log: String) -> Bool {
        log.split(whereSeparator: \.isNewline).contains { line in
            guard line.contains("file not found"), let open = line.firstIndex(of: "'") else { return false }
            let name = line[line.index(after: open)...].prefix { $0 != "'" }
            return !name.isEmpty && !name.contains(".") && !name.contains("/")
        }
    }

    /// The compiler's first error, in words a user can act on.
    static func compilerProblem(_ log: String) -> String {
        if log.contains("agree to the Xcode") || log.contains("Xcode license") || log.contains("xcodebuild -license") {
            return "Xcode's licence has not been accepted yet. Open Xcode once and accept it, then build again."
        }
        if log.contains("invalid active developer path") || log.contains("xcrun: error") {
            return "Apple's command line tools are missing or broken. Install them again, then build again."
        }
        if missesStandardHeader(log) {
            return "Apple's command line tools are incomplete (the C++ library cannot be found). Install them again (xcode-select --install), or install Xcode, then build again."
        }
        let lines = log.split(whereSeparator: \.isNewline).map(String.init)
        if let e = lines.first(where: { $0.contains("error:") }) {
            let short = e.components(separatedBy: "error:").last?.trimmingCharacters(in: .whitespaces) ?? e
            return "\(short) (the SDK may be newer than this plugin: tell AlphaReplica's developers which SDK version)."
        }
        return lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? "no message"
    }
}
