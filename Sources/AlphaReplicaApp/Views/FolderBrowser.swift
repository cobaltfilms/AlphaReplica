import SwiftUI
import ReplicaEngine

/// Browse the plugged-in drives and pick a folder, without leaving the app.
/// Left: drives (and home). Right: the folders of the current place; click selects,
/// double-click opens; the path bar goes back up.
struct FolderBrowser: View {
    let title: String
    let action: String
    var start: URL?
    /// Destinations often need a fresh folder (RUSHES_DAY04…).
    var allowsNewFolder = false
    let onChoose: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var volumes: [MountedVolume] = []
    @State private var current: URL?
    @State private var folders: [Entry] = []
    @State private var selection: URL?
    @State private var loading = false
    @State private var naming = false
    @State private var newName = ""
    @State private var error: String?

    struct Entry: Identifiable, Hashable {
        var id: URL { url }
        let url: URL
        let items: Int?
        let modified: Date?
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(Theme.ui(14, .semibold))
                if let error { Text(error).font(Theme.ui(11)).foregroundStyle(Theme.error).lineLimit(1) }
                Spacer()
                if allowsNewFolder {
                    Button("New folder…") { newName = ""; naming = true }.buttonStyle(ConsoleButtonStyle(small: true)).disabled(current == nil)
                }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(ConsoleButtonStyle(small: true))
                Button(chooseLabel) {
                    if let u = selection ?? current { onChoose(u); dismiss() }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(ConsoleButtonStyle(primary: true, small: true))
                .disabled(selection == nil && current == nil)
            }
            .padding(12)
            .background(Theme.b3)
            HStack(spacing: 1) {
                sidebar.frame(width: 220)
                VStack(spacing: 0) {
                    pathBar
                    list
                }
            }
            .background(Theme.line)
        }
        .frame(width: 820, height: 520)
        .alert("New folder", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { createFolder() }
        } message: { Text("Created in \(current.map(displayName) ?? "")") }
        .background(Theme.b1)
        .preferredColorScheme(.dark)
        .onAppear {
            volumes = VolumeMonitor.list()
            open(start ?? volumes.first(where: { !$0.isInternal })?.url ?? URL(fileURLWithPath: NSHomeDirectory()))
        }
    }

    var chooseLabel: String {
        let u = selection ?? current
        return "\(action) “\(u.map(displayName) ?? "")”"
    }

    func displayName(_ u: URL) -> String {
        volumes.first { $0.url.path == u.path }?.name ?? u.lastPathComponent
    }

    var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SectionLabel(title: "Drives")
                ForEach(volumes) { v in
                    place(v.url, v.name, v.isNetwork ? "network" : v.isInternal ? "internaldrive" : "externaldrive",
                          detail: "\(ByteCount.format(v.available)) free")
                }
                SectionLabel(title: "This Mac")
                place(URL(fileURLWithPath: NSHomeDirectory()), "Home", "house", detail: nil)
                place(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop"), "Desktop", "menubar.dock.rectangle", detail: nil)
            }
        }
        .background(Theme.b2)
    }

    func place(_ url: URL, _ name: String, _ icon: String, detail: String?) -> some View {
        let on = current.map { $0.path == url.path || $0.path.hasPrefix(url.path + "/") && url.path != "/" } ?? false
        return Button { open(url) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 16).foregroundStyle(on ? Theme.accent : Theme.t3)
                VStack(alignment: .leading, spacing: 0) {
                    Text(name).font(Theme.ui(12)).lineLimit(1)
                    if let detail { Text(detail).font(Theme.ui(10)).foregroundStyle(Theme.t3) }
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(on ? Theme.accent.opacity(0.1) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Breadcrumbs from the drive root to the current folder.
    var pathBar: some View {
        HStack(spacing: 4) {
            if let c = current {
                ForEach(crumbs(c), id: \.self) { u in
                    Button(displayName(u)) { open(u) }.buttonStyle(.plain)
                        .font(Theme.ui(11.5, u == c ? .semibold : .regular)).foregroundStyle(u == c ? Theme.t1 : Theme.t2)
                    if u != c { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(Theme.t3) }
                }
            }
            Spacer()
            if loading { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 12).frame(height: 32)
        .background(Theme.b3)
    }

    func crumbs(_ u: URL) -> [URL] {
        let root = volumes.map(\.url).filter { u.path == $0.path || u.path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
            ?? URL(fileURLWithPath: "/")
        var out: [URL] = []
        var x = u.standardizedFileURL
        while true {
            out.insert(x, at: 0)
            if x.path == root.path || x.path == "/" { break }
            x = x.deletingLastPathComponent()
        }
        return out
    }

    var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(folders) { e in
                    let sel = selection == e.url
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill").foregroundStyle(sel ? Theme.accent : Theme.t3)
                        Text(e.url.lastPathComponent).font(Theme.ui(12)).lineLimit(1)
                        Spacer()
                        if let n = e.items { Text("\(n) item\(n == 1 ? "" : "s")").font(Theme.mono(10.5)).foregroundStyle(Theme.t3) }
                        if let m = e.modified { Text(Self.date.string(from: m)).font(Theme.mono(10.5)).foregroundStyle(Theme.t3).frame(width: 110, alignment: .trailing) }
                        Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(Theme.t3)
                    }
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(sel ? Theme.accent.opacity(0.14) : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { open(e.url) }
                    .simultaneousGesture(TapGesture().onEnded { selection = e.url })
                }
                if folders.isEmpty && !loading {
                    Text("No folders here. Choose this one, or go back.").font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(20)
                }
            }
        }
        .background(Theme.b2)
    }

    func createFolder() {
        let name = newName.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        guard let c = current, !name.isEmpty else { return }
        let u = c.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false)
            error = nil
            open(c)
            selection = u
        } catch { self.error = error.localizedDescription }
    }

    static let date: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f }()

    func open(_ url: URL) {
        current = url
        selection = nil
        loading = true
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .isPackageKey],
                                                     options: [.skipsHiddenFiles])) ?? []
            let entries = items.compactMap { u -> Entry? in
                guard let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .isPackageKey]),
                      v.isDirectory == true, v.isPackage != true else { return nil }
                let n = (try? fm.contentsOfDirectory(atPath: u.path))?.filter { !$0.hasPrefix(".") }.count
                return Entry(url: u, items: n, modified: v.contentModificationDate)
            }
            .sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
            await MainActor.run {
                if current == url { folders = entries; loading = false }
            }
        }
    }
}
