import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ReplicaMedia

/// RAW tools: which camera makers' tools read which clips on this Mac, and installing them from what
/// the user downloaded — a .dmg, .zip or folder dropped on the window or chosen — with the checks in
/// MediaTools (the vendor's own signature, the tool starts). A clip can be tried with each tool.
struct MediaToolsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var tick = 0
    @State private var busy: String?
    @State private var outcome: Outcome?
    @State private var dropping = false
    @State private var testing: ToolTest?
    /// Apple's compiler is there (nil: still asking).
    @State private var compiler: Bool?

    struct Outcome { let ok: Bool; let text: String }
    struct ToolTest: Identifiable { let id = UUID(); let provider: any MediaProvider; let clip: URL }

    var body: some View {
        let _ = tick
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    arriCard
                    redCard
                    brawCard
                    sonyCard
                    canonCard
                    pluginsCard
                }
                .padding(14)
            }
            footer
        }
        .frame(width: 640, height: 640)
        .background(Theme.b1)
        .preferredColorScheme(.dark)
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Theme.accent.opacity(0.06)).padding(6).allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            guard let item = providers.first else { return false }
            _ = item.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in install(url) }
            }
            return true
        }
        .sheet(item: $testing) { t in ClipTestView(provider: t.provider, clip: t.clip) }
        .onAppear { MediaProviders.reload(); tick += 1; checkCompiler() }
    }

    var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text("RAW tools").font(Theme.ui(15, .semibold))
                Text("RAW clips are read through the camera makers' own tools: they give the stills and camera details of the picture report. Copies are verified without them.")
                    .font(Theme.ui(11)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 16)
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(ConsoleButtonStyle(primary: true, small: true))
        }
        .padding(14)
        .background(Theme.b3)
    }

    var footer: some View {
        HStack(alignment: .top, spacing: 8) {
            if let busy {
                ProgressView().controlSize(.small)
                Text(busy).foregroundStyle(Theme.t2)
            } else if let outcome {
                Image(systemName: outcome.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(outcome.ok ? Theme.ok : Theme.error)
                Text(outcome.text).foregroundStyle(outcome.ok ? Theme.t1 : Theme.error).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else {
                Image(systemName: "arrow.down.doc").foregroundStyle(Theme.t3)
                Text("Drop what you downloaded (.dmg, .zip, folder) or a plugin folder on this window.").foregroundStyle(Theme.t3)
            }
            Spacer()
        }
        .font(Theme.ui(11))
        .padding(12)
        .frame(minHeight: 44)
        .background(Theme.b3)
    }

    // MARK: Cards

    var arriCard: some View {
        let tool = MediaTools.arri
        let provider = ARRIReferenceToolProvider()
        let installed = MediaTools.installedExecutable(tool)
        let stray = MediaTools.strays().first { $0.tool == tool }
        return Card(title: "ARRI", formats: tool.formats, state: provider.isAvailable ? .ready : .missing) {
            if let exe = provider.tool {
                ToolFacts(exe: exe, askVersion: true)
                ToolUpdates(tool: "art-cmd", vendor: "ARRI") { MediaTools.version(of: exe)?.split(separator: " ").first.map(String.init) }
                HStack(spacing: 6) {
                    Button("Test with a clip…") { chooseClip(for: provider) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([exe]) }
                    if installed != nil { Button("Remove") { remove(tool) } }
                    Button("ARRI's download page") { NSWorkspace.shared.open(tool.downloadPage) }
                    Spacer()
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            }
            if let stray, installed == nil {
                Note(text: "A copy of \(tool.name) is in the Plugins folder (“\(stray.folder.lastPathComponent)”), where AlphaReplica does not use it. Installing it checks ARRI's signature and moves it to AlphaReplica's tools.")
                Button("Install this copy") { install(stray.folder) }.buttonStyle(ConsoleButtonStyle(primary: true, small: true))
            } else if !provider.isAvailable {
                Steps(lines: ["Download “\(tool.name)” for macOS from ARRI's site (free).",
                              "Drop the downloaded .dmg on this window, or choose it. AlphaReplica checks ARRI's signature and installs it."])
                HStack(spacing: 6) {
                    Button("Open ARRI's download page") { NSWorkspace.shared.open(tool.downloadPage) }
                    Button("Choose the download…") { chooseDownload() }
                    Spacer()
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            }
        }
    }

    var redCard: some View {
        let tool = MediaTools.red
        let provider = REDlineProvider()
        return Card(title: "RED", formats: tool.formats, state: provider.isAvailable ? .ready : .missing) {
            if let exe = provider.tool {
                ToolFacts(exe: exe, askVersion: false)
                ToolUpdates(tool: "redline", vendor: "RED") { nil }
                HStack(spacing: 6) {
                    Button("Test with a clip…") { chooseClip(for: provider) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([exe]) }
                    Button("RED's download page") { NSWorkspace.shared.open(tool.downloadPage) }
                    Spacer()
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            } else {
                Steps(lines: ["Download REDCINE-X PRO for Mac from RED's site (free) and install it with its installer.",
                              "AlphaReplica finds REDline inside it: press Check again."])
                HStack(spacing: 6) {
                    Button("Open RED's download page") { NSWorkspace.shared.open(tool.downloadPage) }
                    Button("Check again") { MediaProviders.reload(); tick += 1 }
                    Spacer()
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            }
        }
    }

    var brawCard: some View {
        let plugin = ExternalPlugin.scan(MediaProviders.pluginFolder).plugins.first { $0.extensions.contains("braw") }
        let sdk = BRAWPlugin.sdkInstalled()
        let sdkName = "The Blackmagic RAW SDK\(BRAWPlugin.sdkVersion().map { " \($0)" } ?? "")"
        let source = BRAWPlugin.bundledSource
        return Card(title: "Blackmagic", formats: "BRAW", state: plugin != nil ? .ready : .missing) {
            if let plugin {
                let folder = plugin.executable.deletingLastPathComponent()
                ToolFacts(exe: plugin.executable, askVersion: false,
                          caption: BRAWPlugin.sdkVersion(folder).map { "AlphaReplica's plugin, built on this Mac with Blackmagic RAW SDK \($0)" })
                ToolUpdates(tool: "braw-sdk", vendor: "Blackmagic") { BRAWPlugin.sdkVersion() ?? BRAWPlugin.sdkVersion(folder) }
                HStack(spacing: 6) {
                    Button("Test with a clip…") { chooseClip(for: plugin) }
                    if sdk, source != nil, compiler == true { Button("Build again") { buildBRAW() }.disabled(busy != nil) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([plugin.executable]) }
                    Button("Remove") { removePlugin(plugin) }
                    Button("Blackmagic's SDK page") { NSWorkspace.shared.open(MediaTools.brawSDKPage) }
                    Spacer()
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            } else if !sdk {
                Steps(lines: ["Download the Blackmagic RAW SDK for macOS from Blackmagic's site (free) and install it.",
                              "Come back here and press Build the plugin: AlphaReplica makes its BRAW reader with the SDK."])
                Note(text: "Blackmagic RAW Player or DaVinci Resolve alone are not enough.")
                HStack(spacing: 6) {
                    Button("Open Blackmagic's SDK page") { NSWorkspace.shared.open(MediaTools.brawSDKPage) }
                    Button("Check again") { MediaProviders.reload(); tick += 1 }
                    Spacer()
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            } else if compiler == false {
                Note(text: "\(sdkName) is installed. To make its BRAW reader, AlphaReplica needs Apple's command line tools (free, from Apple).")
                HStack(spacing: 6) {
                    Button("Install Apple's command line tools") { BRAWPlugin.installCompiler() }.buttonStyle(ConsoleButtonStyle(primary: true, small: true))
                    Button("Check again") { checkCompiler() }.buttonStyle(ConsoleButtonStyle(small: true))
                    Spacer()
                }
            } else if source == nil {
                Note(text: "\(sdkName) is installed, but this development build carries no plugin source: run Plugins/braw/build.sh, or use the app built by make-app.sh.")
            } else {
                Note(text: "\(sdkName) is installed. AlphaReplica makes its BRAW reader with it, checks it reads Blackmagic's sample clip and installs it, in a few seconds.")
                Button("Build the plugin") { buildBRAW() }
                    .buttonStyle(ConsoleButtonStyle(primary: true, small: true)).disabled(compiler == nil || busy != nil)
            }
        }
    }

    var sonyCard: some View {
        let found = SonyRAWViewerProvider.find()
        let ready: URL? = { if case .ready(let u) = found { return u }; return nil }()
        return Card(title: "Sony", formats: "X-OCN", state: ready != nil ? .ready : .missing) {
            if let exe = ready {
                ToolFacts(exe: exe, askVersion: true, caption: nil)
                Note(text: "AlphaReplica runs RAW Viewer's exporter where Sony installed it and never copies it. Camera details of every Sony clip also come from the XML the camera writes beside it.")
                ToolUpdates(tool: "rawviewer", vendor: "Sony") { SonyRAWViewerProvider.installedVersion }
                HStack(spacing: 6) {
                    Button("Test with a clip…") { chooseClip(for: SonyRAWViewerProvider(tool: exe)) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([SonyRAWViewerProvider.app]) }
                    Button("Sony's download page") { NSWorkspace.shared.open(SonyRAWViewerProvider.downloadPage) }
                    Spacer()
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            } else {
                if case .refused(_, let why) = found {
                    Note(text: "RAW Viewer is installed, but AlphaReplica does not use it: \(why). Install it again from Sony's site.")
                } else {
                    Steps(lines: ["Download RAW Viewer for Mac from Sony's site (free) and install it in Applications.",
                                  "Press Check again: AlphaReplica finds it there and checks Sony's signature."])
                    Note(text: "Without it, X-OCN clips are copied and verified, with the camera details from the XML beside each clip, but without stills.")
                }
                HStack(spacing: 6) {
                    Button("Open Sony's download page") { NSWorkspace.shared.open(SonyRAWViewerProvider.downloadPage) }
                    Button("Check again") { MediaProviders.reload(); tick += 1 }
                    Spacer()
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            }
        }
    }

    var canonCard: some View {
        Card(title: "Canon", formats: "Cinema RAW Light", state: .none) {
            Note(text: "No tool yet: Canon gives its SDK on request. Cinema RAW Light clips are copied and verified like any file, without stills or camera details.")
        }
    }

    var pluginsCard: some View {
        let scan = ExternalPlugin.scan(MediaProviders.pluginFolder)
        let others = scan.plugins.filter { !$0.extensions.contains("braw") }
        return Card(title: "Plugins", formats: "other formats", state: .none) {
            if others.isEmpty && scan.refused.isEmpty {
                Note(text: "A plugin is a folder with a plugin.json and a program that reads one format (docs/plugins.md). None is installed.")
            }
            ForEach(others, id: \.id) { p in
                HStack(spacing: 8) {
                    Image(systemName: "puzzlepiece.extension").foregroundStyle(Theme.t2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(p.name).font(Theme.ui(11.5, .medium))
                        Text(p.extensions.sorted().joined(separator: ", ").uppercased()).font(Theme.ui(10)).foregroundStyle(Theme.t3)
                    }
                    Spacer()
                    Button("Test with a clip…") { chooseClip(for: p) }
                    Button("Remove") { removePlugin(p) }
                }
                .buttonStyle(ConsoleButtonStyle(small: true))
            }
            ForEach(scan.refused, id: \.folder) { r in
                Label("“\(r.folder)” is not loaded: \(r.why)", systemImage: "exclamationmark.triangle")
                    .font(Theme.ui(11)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button("Install a plugin…") { chooseDownload() }
                Button("Plugins folder") {
                    try? FileManager.default.createDirectory(at: MediaProviders.pluginFolder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(MediaProviders.pluginFolder)
                }
                Spacer()
            }
            .buttonStyle(ConsoleButtonStyle(small: true))
        }
    }

    // MARK: Actions

    func install(_ url: URL) {
        guard busy == nil else { return }
        busy = "Checking and installing “\(url.lastPathComponent)”…"
        outcome = nil
        Task {
            let r = await Task.detached { Result { try MediaTools.install(from: url) } }.value
            busy = nil
            switch r {
            case .success(let i):
                let by = i.signature.developerID ? ", signed by \(i.signature.organisation ?? "its maker")" : ""
                outcome = Outcome(ok: true, text: "\(i.name)\(i.version.map { " \($0)" } ?? "") is installed\(by).")
            case .failure(let e):
                outcome = Outcome(ok: false, text: "\(e)")
            }
            MediaProviders.reload()
            tick += 1
        }
    }

    func checkCompiler() {
        Task { compiler = await Task.detached { BRAWPlugin.compilerAvailable() }.value }
    }

    func buildBRAW() {
        guard busy == nil, let source = BRAWPlugin.bundledSource else { return }
        busy = "Building the Blackmagic RAW plugin…"
        outcome = nil
        Task {
            let r = await Task.detached { Result { try BRAWPlugin.build(source: source) } }.value
            busy = nil
            switch r {
            case .success(let i):
                let checked = FileManager.default.fileExists(atPath: BRAWPlugin.sample().path) ? " It reads Blackmagic's sample clip." : ""
                outcome = Outcome(ok: true, text: "The Blackmagic RAW plugin is installed, \(i.version ?? "built on this Mac").\(checked)")
            case .failure(let e):
                outcome = Outcome(ok: false, text: "\(e)")
            }
            MediaProviders.reload()
            tick += 1
        }
    }

    func remove(_ tool: VendorTool) {
        do { try MediaTools.remove(tool); outcome = Outcome(ok: true, text: "\(tool.name) was moved to the Trash.") }
        catch { outcome = Outcome(ok: false, text: "\(tool.name) could not be removed: \(error.localizedDescription)") }
        MediaProviders.reload(); tick += 1
    }

    func removePlugin(_ p: ExternalPlugin) {
        let id = p.executable.deletingLastPathComponent().lastPathComponent
        do { try MediaTools.removePlugin(id: id); outcome = Outcome(ok: true, text: "The plugin “\(p.name)” was moved to the Trash.") }
        catch { outcome = Outcome(ok: false, text: "“\(p.name)” could not be removed: \(error.localizedDescription)") }
        MediaProviders.reload(); tick += 1
    }

    func chooseDownload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.message = "Choose what you downloaded: a disk image (.dmg), a .zip, a .tar.gz or a folder."
        panel.prompt = "Install"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let url = panel.url { install(url) }
    }

    func chooseClip(for provider: any MediaProvider) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = provider.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose a clip for \(provider.name) (\(provider.extensions.sorted().joined(separator: ", ")))."
        panel.prompt = "Test"
        if panel.runModal() == .OK, let url = panel.url { testing = ToolTest(provider: provider, clip: url) }
    }
}

// MARK: - Pieces

private struct Card<Content: View>: View {
    enum State { case ready, missing, none }
    let title: String
    let formats: String
    let state: State
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: state == .ready ? "checkmark.circle.fill" : state == .missing ? "circle.dashed" : "minus.circle")
                    .foregroundStyle(state == .ready ? Theme.ok : Theme.t3)
                Text(title).font(Theme.ui(13, .semibold))
                Text(formats).font(Theme.ui(11)).foregroundStyle(Theme.t3)
                Spacer()
                if state == .ready { Text("Ready").font(Theme.ui(10.5, .medium)).foregroundStyle(Theme.ok) }
                else if state == .missing { Text("Not installed").font(Theme.ui(10.5)).foregroundStyle(Theme.t3) }
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.b2))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
    }
}

private struct Note: View {
    let text: String
    var body: some View {
        Text(text).font(Theme.ui(11)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
    }
}

private struct Steps: View {
    let lines: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(lines.enumerated()), id: \.offset) { item in
                HStack(alignment: .top, spacing: 6) {
                    Text("\(item.offset + 1).").font(Theme.mono(11)).foregroundStyle(Theme.t3)
                    Text(item.element).font(Theme.ui(11)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The file that runs, its version and who signed it (worked out off the main thread).
/// An installed tool against AlphaReplica's catalogue (ToolCatalog): a newer version, or what this
/// version is known not to read. Says nothing when there is nothing to say; the vendor's download
/// page is always one button away beside it.
private struct ToolUpdates: View {
    let tool: String
    let vendor: String
    let installed: @Sendable () -> String?
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(lines, id: \.self) { line in
                Label(line, systemImage: "arrow.down.circle").font(Theme.ui(11)).foregroundStyle(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: tool) {
            let tool = tool, vendor = vendor, installed = installed
            lines = await Task.detached { () -> [String] in
                let catalog = ToolCatalog.current(), version = installed()
                var out: [String] = []
                if case .updateAvailable(let latest) = catalog.status(of: tool, installed: version) {
                    out.append("Version \(latest) is out (this Mac has \(version ?? "an older one")): get it from \(vendor)'s download page.")
                }
                if let limit = catalog.limit(of: tool, installed: version) { out.append(limit) }
                return out
            }.value
        }
    }
}

private struct ToolFacts: View {
    let exe: URL
    let askVersion: Bool
    /// Said instead of the signature (a plugin built on this Mac has none worth showing).
    var caption: String?
    @State private var facts: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(caption ?? facts ?? "Checking…").font(Theme.ui(11)).foregroundStyle(Theme.t2)
            Text(exe.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(Theme.mono(10)).foregroundStyle(Theme.t3)
                .lineLimit(1).truncationMode(.middle).help(exe.path)
        }
        .task(id: exe) {
            guard caption == nil else { return }
            let exe = exe, askVersion = askVersion
            facts = await Task.detached { () -> String in
                let sig = MediaTools.signature(of: exe)
                var parts: [String] = []
                if askVersion, let v = MediaTools.version(of: exe) { parts.append("Version \(v)") }
                parts.append(sig.developerID ? "signed by \(sig.organisation ?? "a Developer ID")"
                             : sig.valid ? "signed, not with a Developer ID" : "not signed")
                return parts.joined(separator: " · ")
            }.value
        }
    }
}

/// What one tool makes of one clip: the still, what AlphaReplica reads, everything the tool reported.
struct ClipTestView: View {
    let provider: any MediaProvider
    let clip: URL
    @Environment(\.dismiss) private var dismiss
    @State private var result: MediaTools.ClipTest?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(provider.name).font(Theme.ui(13, .semibold))
                    Text(clip.lastPathComponent).font(Theme.mono(10.5)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Copy as text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .disabled(result == nil)
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .buttonStyle(ConsoleButtonStyle(small: true))
            .padding(12)
            .background(Theme.b3)
            if let r = result {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let p = r.problem {
                            Label(p, systemImage: "exclamationmark.triangle.fill").font(Theme.ui(11.5)).foregroundStyle(Theme.warn)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                        if let d = r.still, let img = NSImage(data: d) {
                            Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: .infinity, maxHeight: 300)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        let rows = Self.rows(r.info)
                        if !rows.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("What AlphaReplica reads").font(Theme.ui(11, .semibold)).foregroundStyle(Theme.t2)
                                ForEach(rows, id: \.0) { row in Row(key: row.0, value: row.1) }
                            }
                        }
                        if !r.reported.isEmpty {
                            DisclosureGroup("Everything \(provider.name) reported (\(r.reported.count) values)") {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(r.reported, id: \.key) { kv in Row(key: kv.key, value: kv.value) }
                                }
                                .padding(.top, 4)
                            }
                            .font(Theme.ui(11)).foregroundStyle(Theme.t2)
                        }
                        Text(String(format: "%.1f s", r.seconds)).font(Theme.ui(10)).foregroundStyle(Theme.t3)
                    }
                    .padding(14)
                }
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("\(provider.name) is reading the clip…").font(Theme.ui(11.5)).foregroundStyle(Theme.t2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 620, height: 600)
        .background(Theme.b1)
        .preferredColorScheme(.dark)
        .task {
            let p = provider, c = clip
            result = await Task.detached { MediaTools.test(p, clip: c) }.value
        }
    }

    private struct Row: View {
        let key: String
        let value: String
        var body: some View {
            HStack(alignment: .top, spacing: 8) {
                Text(key).font(Theme.ui(11)).foregroundStyle(Theme.t3).frame(width: 190, alignment: .leading)
                Text(value).font(Theme.mono(11)).foregroundStyle(Theme.t1).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func rows(_ i: ClipInfo?) -> [(String, String)] {
        guard let i else { return [] }
        var out: [(String, String)] = []
        if let c = i.codec { out.append(("Codec", c)) }
        if let w = i.width, let h = i.height { out.append(("Picture", "\(w) × \(h)")) }
        if let f = i.fps { out.append(("Frame rate", String(format: "%.3f", f).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression))) }
        if let d = i.duration { out.append(("Duration", String(format: "%.2f s", d))) }
        if let t = i.timecode { out.append(("Timecode", t)) }
        if let a = i.audioChannels { out.append(("Audio channels", "\(a)")) }
        let names = ["camera": "Camera", "iso": "ISO / EI", "wb": "White balance", "tint": "Tint", "lens": "Lens",
                     "focal": "Focal length", "shutter": "Shutter", "sensorFps": "Sensor frame rate"]
        for k in ["camera", "iso", "wb", "tint", "lens", "focal", "shutter", "sensorFps"] { if let v = i.camera[k] { out.append((names[k]!, v)) } }
        for (k, v) in i.camera.sorted(by: { $0.key < $1.key }) where names[k] == nil { out.append((k, v)) }
        return out
    }

    var text: String {
        guard let r = result else { return "" }
        var lines = ["\(provider.name) · \(clip.lastPathComponent)"]
        if let p = r.problem { lines.append("Problem: \(p)") }
        lines.append("Still: \(r.still == nil ? "none" : "yes")")
        lines += Self.rows(r.info).map { "\($0.0): \($0.1)" }
        if !r.reported.isEmpty {
            lines.append("")
            lines.append("Reported by \(provider.name):")
            lines += r.reported.map { "\($0.key): \($0.value)" }
        }
        return lines.joined(separator: "\n")
    }
}
