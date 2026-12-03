import SwiftUI

/// Look through a cloud account's folders and pick one: from the account's top (My Drive, or the
/// folder or shared drive the account was given; an S3 account's buckets; the SFTP login folder)
/// down. Click selects, double-click opens, the path bar goes back up. Nothing is written to the
/// cloud: a new folder is made there by the first copy.
struct CloudFolderBrowser: View {
    let remote: String
    /// The folder typed so far; the browser opens there (or at the top if it cannot be read).
    var start = ""
    /// The folders directly inside a path ("" is the account's top).
    let load: @Sendable (String) async throws -> [String]
    let onChoose: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var current = ""
    @State private var folders: [String] = []
    @State private var selection: String?
    @State private var loading = false
    @State private var error: String?
    @State private var naming = false
    @State private var newName = ""
    @State private var opened = false

    /// The folder Choose gives: the selected one, or the one open.
    var chosen: String { selection.map { Self.join(current, $0) } ?? current }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Choose a folder").font(Theme.ui(14, .semibold))
                Text(remote).font(Theme.mono(11)).foregroundStyle(Theme.t3).lineLimit(1)
                Spacer()
                Button("New folder…") { newName = ""; naming = true }.buttonStyle(ConsoleButtonStyle(small: true))
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(ConsoleButtonStyle(small: true))
                Button("Choose “\(display(chosen))”") { onChoose(chosen); dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(ConsoleButtonStyle(primary: true, small: true))
            }
            .padding(12)
            .background(Theme.b3)
            pathBar
            list
            if let error {
                Text(error).font(Theme.ui(11)).foregroundStyle(Theme.error).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 8).background(Theme.b2)
            }
        }
        .frame(width: 640, height: 460)
        .background(Theme.b1)
        .preferredColorScheme(.dark)
        .alert("New folder", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Choose") {
                let name = newName.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
                guard !name.isEmpty, name != ".", name != ".." else { return }
                onChoose(Self.join(current, name))
                dismiss()
            }
        } message: { Text("Inside \(display(current)). It is created in the cloud by the first copy.") }
        .onAppear {
            guard !opened else { return }
            opened = true
            open(Self.clean(start), fallBackToTop: true)
        }
    }

    func display(_ path: String) -> String { path.isEmpty ? "\(remote) (top)" : (path.split(separator: "/").last.map(String.init) ?? path) }

    var pathBar: some View {
        HStack(spacing: 4) {
            ForEach(Self.crumbs(current), id: \.self) { p in
                Button(p.isEmpty ? remote : String(p.split(separator: "/").last ?? "")) { open(p) }.buttonStyle(.plain)
                    .font(Theme.ui(11.5, p == current ? .semibold : .regular)).foregroundStyle(p == current ? Theme.t1 : Theme.t2)
                if p != current { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(Theme.t3) }
            }
            Spacer()
            if loading { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 12).frame(height: 32)
        .background(Theme.b2)
    }

    var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(folders, id: \.self) { f in
                    let sel = selection == f
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill").foregroundStyle(sel ? Theme.accent : Theme.t3)
                        Text(f).font(Theme.ui(12)).lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(Theme.t3)
                    }
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(sel ? Theme.accent.opacity(0.14) : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { open(Self.join(current, f)) }
                    .simultaneousGesture(TapGesture().onEnded { selection = f })
                }
                if folders.isEmpty && !loading && error == nil {
                    Text("No folders here. Choose this one, make a new one, or go back.")
                        .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(20)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .background(Theme.b1)
    }

    func open(_ path: String, fallBackToTop: Bool = false) {
        current = path
        selection = nil
        error = nil
        loading = true
        let load = self.load
        Task {
            do {
                let list = try await load(path)
                guard current == path else { return }
                folders = list
                loading = false
            } catch {
                guard current == path else { return }
                loading = false
                folders = []
                if fallBackToTop && !path.isEmpty { open("") } else { self.error = "\(error)" }
            }
        }
    }

    static func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : a + "/" + b }

    static func clean(_ s: String) -> String {
        s.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0 != "." }.joined(separator: "/")
    }

    /// "", "Rushes", "Rushes/PEX" for "Rushes/PEX".
    static func crumbs(_ path: String) -> [String] {
        var out = [""]
        var acc = ""
        for part in path.split(separator: "/") { acc = join(acc, String(part)); out.append(acc) }
        return out
    }
}
