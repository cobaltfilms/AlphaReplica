import SwiftUI
import ReplicaEngine

/// Every finished transfer, newest first, with its certificate.
struct HistoryView: View {
    @EnvironmentObject var model: OffloadModel
    @State private var tab = 0
    @State private var query = ""
    /// nil: everything; "": COPY; else a project's name.
    @State private var scope: String?

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(tabs: ["History"], selected: $tab, note: "\(model.history.count) transfers")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.t3)
                TextField("Card, project or day", text: $query).textFieldStyle(.plain)
                Menu(scope.map { $0.isEmpty ? "Copy" : $0 } ?? "All projects") {
                    Button("All projects and copies") { scope = nil }
                    Button("Copy") { scope = "" }
                    let names = Array(Set(model.history.filter { $0.mode == .offload }.map(\.project))).filter { !$0.isEmpty }.sorted()
                    if !names.isEmpty { Divider() }
                    ForEach(names, id: \.self) { n in Button(n) { scope = n } }
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            .font(Theme.ui(12))
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.rgb(0x121212)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.rgb(0x2A2A2A))))
            .padding(12)
            header
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filtered) { row($0) }
                }
            }
            if filtered.isEmpty {
                Text(model.history.isEmpty ? "Finished transfers appear here, with their certificates." : "Nothing matches “\(query)”.")
                    .font(Theme.ui(12)).foregroundStyle(Theme.t3).frame(maxHeight: .infinity)
            }
        }
        .background(Theme.b2)
    }

    var filtered: [HistoryEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let inScope = model.history.filter { h in
            guard let s = scope else { return true }
            return s.isEmpty ? h.mode == .copy : h.mode == .offload && h.project == s
        }
        guard !q.isEmpty else { return inScope }
        return inScope.filter { "\($0.card) \($0.project) \($0.shootDay)".lowercased().contains(q) }
    }

    var header: some View {
        HStack(spacing: 0) {
            Caps("Date").frame(width: 150, alignment: .leading)
            Caps("Card").frame(width: 180, alignment: .leading)
            Caps("Project · day").frame(width: 220, alignment: .leading)
            Caps("Files").frame(width: 70, alignment: .trailing)
            Caps("Size").frame(width: 100, alignment: .trailing)
            Caps("Destinations").padding(.leading, 24).frame(maxWidth: .infinity, alignment: .leading)
            Caps("Verdict").frame(width: 200, alignment: .leading)
        }
        .padding(.horizontal, 14).padding(.bottom, 6)
    }

    func row(_ h: HistoryEntry) -> some View {
        HStack(spacing: 0) {
            Text(Self.date.string(from: h.date)).font(Theme.mono(11)).foregroundStyle(Theme.t2).frame(width: 150, alignment: .leading)
            Text(h.card).font(Theme.ui(12, .semibold)).frame(width: 180, alignment: .leading).lineLimit(1)
            Text(h.mode == .copy ? "Copy" : [h.project, h.shootDay].filter { !$0.isEmpty }.joined(separator: " · "))
                .foregroundStyle(h.mode == .copy ? Theme.t3 : Theme.t2).frame(width: 220, alignment: .leading).lineLimit(1)
            Text("\(h.files)").font(Theme.mono(11)).frame(width: 70, alignment: .trailing)
            Text(ByteCount.format(h.bytes)).font(Theme.mono(11)).frame(width: 100, alignment: .trailing)
            Text(zip(h.destinations, h.states).map { "\(model.destinationName(forPath: $0)) \($1 == "sealed" ? "✓" : $1 == "failed" ? "✗" : "·")" }.joined(separator: "   "))
                .help(zip(h.destinations, h.states).map { "\($0) — \($1)" }.joined(separator: "\n"))
                .font(Theme.mono(10.5)).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.middle)
                .padding(.leading, 24).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Pill(text: h.sealed ? "Sealed" : "Not sealed", style: h.sealed ? .ok : .error).frame(width: 84, alignment: .leading)
                if let c = h.certificate {
                    Button("Certificate") { NSWorkspace.shared.open(URL(fileURLWithPath: c)) }.buttonStyle(ConsoleButtonStyle(small: true))
                    Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: c)]) } label: { Image(systemName: "folder") }
                        .buttonStyle(ConsoleButtonStyle(small: true)).help("Show the PDF, CSV and JSON in Finder")
                }
            }
            .frame(width: 200, alignment: .leading)
        }
        .font(Theme.ui(12))
        .padding(.horizontal, 14).frame(height: 36)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    static let date: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f }()
}
