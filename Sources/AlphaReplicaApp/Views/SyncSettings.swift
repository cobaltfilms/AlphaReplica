import SwiftUI
import AppKit
import ReplicaSync

/// The right pane: the four tabs of a sync's settings. Every change is saved at once.
struct SyncSettings: View {
    @EnvironmentObject var sync: SyncModel
    @EnvironmentObject var app: OffloadModel
    let task: SyncTask
    let tab: Int

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                switch tab {
                case 1: filter
                case 2: when
                case 3: safety
                default: rules
                }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Theme.ui(12))
    }

    private func bind<T>(_ k: WritableKeyPath<SyncTask, T>) -> Binding<T> {
        Binding(get: { sync.tasks.first { $0.id == task.id }?[keyPath: k] ?? task[keyPath: k] }, set: { v in sync.change { $0[keyPath: k] = v } })
    }
    private func section<V: View>(_ title: String, @ViewBuilder _ body: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 8) { Caps(title); body() }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func note(_ t: String, _ color: Color = Theme.t2) -> some View { Text(t).font(Theme.ui(11)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true) }
    private func pick<T: Hashable>(_ label: String, _ v: Binding<T>, _ all: [(T, String)]) -> some View {
        row(label) { Picker("", selection: v) { ForEach(all, id: \.0) { Text($0.1).tag($0.0) } }.labelsHidden().fixedSize() }
    }
    private func row<V: View>(_ label: String, @ViewBuilder _ value: () -> V) -> some View {
        HStack(spacing: 8) { Text(label).fixedSize(horizontal: false, vertical: true); Spacer(minLength: 4); value() }.frame(minHeight: 24)
    }
    private func check(_ label: String, _ v: Binding<Bool>) -> some View { Toggle(label, isOn: v).toggleStyle(.checkbox) }
    private func number(_ label: String, _ v: Binding<Int>, _ range: ClosedRange<Int>, _ unit: String = "") -> some View {
        row(label) {
            TextField("", value: Binding(get: { v.wrappedValue }, set: { v.wrappedValue = min(max($0, range.lowerBound), range.upperBound) }), format: .number).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 58)
            if !unit.isEmpty { Text(unit).foregroundStyle(Theme.t2) }
        }
    }

    // MARK: Rules

    private var direction: Binding<SyncTask.Direction> {
        Binding(get: { task.direction }, set: { d in
            sync.change {
                $0.direction = d
                // A side that is only read keeps its own folders.
                if d.readOnly == .a, $0.structure == .asB { $0.structure = .asA }
                if d.readOnly == .b, $0.structure == .asA { $0.structure = .asB }
            }
        })
    }

    @ViewBuilder private var rules: some View {
        section("Name") { SyncField(text: bind(\.name), prompt: "Name") }
        section("Direction") {
            Picker("", selection: direction) {
                Text("Two ways").tag(SyncTask.Direction.twoWay); Text("A to B").tag(SyncTask.Direction.aToB); Text("B to A").tag(SyncTask.Direction.bToA)
                Text("Mirror A").tag(SyncTask.Direction.mirrorA); Text("Mirror B").tag(SyncTask.Direction.mirrorB)
            }
            .labelsHidden()
            note(["two-way": "Each side gets what only the other has.", "a-to-b": "B gets what only A has. A is never written.", "b-to-a": "A gets what only B has. B is never written.",
                  "mirror-a": "B becomes the same as A. What only B has goes to B's archive.", "mirror-b": "A becomes the same as B. What only A has goes to A's archive."][task.direction.rawValue]!)
        }
        if task.direction.mirror == nil {
            section("Folder structure") {
                structure(.keep, "Leave each side as it is", "New files go into the folder that corresponds, whatever its name.")
                structure(.asA, "Reproduce the folders of A", "B is rearranged: the same folders, empty ones too. Files are moved, not copied.")
                structure(.asB, "Reproduce the folders of B", "A is rearranged: the same folders, empty ones too. Files are moved, not copied.")
                if task.structure != .keep { check("Give files the same names too", bind(\.sameNames)) }
            }
            section("Same file, other name or place") {
                pick("Names that only look alike", bind(\.copySimilar), [(false, "Ask me"), (true, "Copy both")])
                note("Files with the same contents are always recognised.")
            }
            section("Changes since the last sync") {
                pick("Changed on one side", bind(\.changedOnce), [(.replace, "Newer replaces"), (.ask, "Ask me")])
                pick("Changed on both", bind(\.changedBoth), [(.ask, "Ask me"), (.newer, "Newer wins"), (.a, "A wins"), (.b, "B wins")])
                pick("Removed on one side", bind(\.removed), [(.ask, "Ask me"), (.remove, "Remove on the other"), (.copyBack, "Copy back")])
            }
        }
        if let p = task.problems.first { note(p.prefix(1).uppercased() + p.dropFirst() + ".", Theme.warn) }
    }
    private func structure(_ s: SyncTask.Structure, _ title: String, _ text: String) -> some View {
        let on = task.structure == s, off = (s == .asA && task.direction.readOnly == .b) || (s == .asB && task.direction.readOnly == .a)
        return Button { sync.change { $0.structure = s } } label: {
            HStack(alignment: .top, spacing: 9) {
                Circle().fill(on ? Theme.accent : .clear).overlay(Circle().strokeBorder(Theme.accent)).frame(width: 12, height: 12).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.ui(12.5, .semibold))
                    note(off ? "Not in this direction: that side is only read." : text)
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Theme.rgb(0x262233) : Theme.rgb(0x1F1F1F)).overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(on ? Theme.accent : Theme.rgb(0x333333))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(off).opacity(off ? 0.5 : 1).accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Filter

    @State private var newLeaveOut = ""
    @State private var templateName = ""
    @State private var naming = false

    @ViewBuilder private var filter: some View {
        section("Left out") {
            ForEach(Array(task.filter.leaveOut.enumerated()), id: \.offset) { i, p in
                row(p) { remove("Leave out no more") { sync.change { $0.filter.leaveOut.remove(at: i) } } }.font(Theme.mono(11))
            }
            HStack {
                SyncField(text: $newLeaveOut, prompt: "*.db or a folder", mono: true) { add() }
                Button("Folder…") {
                    guard let u = SyncPanels.folder("A folder of A or B to leave out on both sides", at: task.path(.a)) else { return }
                    for s in [SyncSide.a, .b] where u.path.hasPrefix(task.path(s) + "/") { leaveOut(SyncFilter.pattern(for: String(u.path.dropFirst(task.path(s).count + 1)))) }
                }.buttonStyle(ConsoleButtonStyle(small: true))
            }
            note("A name anywhere, or a path from the top (Films/Private).")
        }
        section("Only files where") { SyncRules(group: bind(\.filter.rules), depth: 0) }
        section("Saved filters") {
            ForEach(app.settings.preferences.syncFilters) { t in
                row(t.name) {
                    Button("Use") { sync.change { $0.filter = t.filter } }.buttonStyle(ConsoleButtonStyle(small: true))
                    remove("Delete this filter") { app.settings.preferences.syncFilters.removeAll { $0.id == t.id } }
                }
            }
            if naming {
                HStack {
                    SyncField(text: $templateName, prompt: "Name") { keep() }
                    Button("Save") { keep() }.buttonStyle(ConsoleButtonStyle(small: true)).disabled(templateName.isEmpty)
                }
            } else {
                Button("Save this filter…") { naming = true }.buttonStyle(ConsoleButtonStyle(small: true)).disabled(task.filter == SyncFilter())
            }
        }
        if let p = task.filter.problems.first { note(p.prefix(1).uppercased() + p.dropFirst() + ".", Theme.warn) }
    }
    private func add() { leaveOut(newLeaveOut.trimmingCharacters(in: .whitespaces)); newLeaveOut = "" }
    private func leaveOut(_ p: String) { if !p.isEmpty, !task.filter.leaveOut.contains(p) { sync.change { $0.filter.leaveOut.append(p) } } }
    private func keep() {
        guard !templateName.isEmpty else { return }
        app.settings.preferences.syncFilters.append(SyncFilterTemplate(name: templateName, filter: task.filter)); templateName = ""; naming = false
    }
    private func remove(_ label: String, _ action: @escaping () -> Void) -> some View { SyncRemoveButton(label: label, action: action) }

    // MARK: When

    @ViewBuilder private var when: some View {
        section("Runs by itself") {
            Toggle("On", isOn: Binding(get: { task.schedule.enabled }, set: { sync.setSchedule($0) })).toggleStyle(.switch).controlSize(.small)
            if task.schedule.enabled && task.schedule.isEmpty { note("Say when, below.", Theme.warn) }
        }
        section("At") {
            ForEach(Array(task.schedule.times.enumerated()), id: \.offset) { i, _ in
                SyncTimeRow(time: Binding(get: { task.schedule.times.indices.contains(i) ? task.schedule.times[i] : .init(every: .day, at: "02:00") },
                                          set: { v in sync.change { if $0.schedule.times.indices.contains(i) { $0.schedule.times[i] = v } } })) { sync.change { $0.schedule.times.remove(at: i) } }
            }
            Button("Add a time…") { sync.change { $0.schedule.times.append(.init(every: .day, at: "02:00")) } }.buttonStyle(ConsoleButtonStyle(small: true))
            check("A time missed runs as soon as it can", bind(\.schedule.catchUp))
        }
        section("When") {
            check("Both folders appear (drive, share)", bind(\.schedule.whenBothAppear))
            check("Files change", bind(\.schedule.whenFilesChange))
            if task.schedule.whenFilesChange {
                number("Still for", bind(\.schedule.settle), 5...86400, "seconds")
                note("On a network share macOS tells only of changes made from this Mac: add a time for the others.")
            }
            check("AlphaReplica opens", Binding(get: { task.schedule.afterLaunch != nil }, set: { on in sync.change { $0.schedule.afterLaunch = on ? 5 : nil } }))
            if task.schedule.afterLaunch != nil { number("After", Binding(get: { task.schedule.afterLaunch ?? 0 }, set: { v in sync.change { $0.schedule.afterLaunch = v } }), 0...1440, "minutes") }
            note("AlphaReplica must be open; closing its window is fine when it stays in the menu bar.")
            SettingsButton(title: "In the background…", tab: .general).buttonStyle(ConsoleButtonStyle(small: true))
        }
        section("Without anyone there") {
            note("What needs a decision is left out, and shown here.")
            number("Stop if it would remove more than", bind(\.removeLimit), 0...1_000_000, "files")
            check("Notify", bind(\.notify))
            SettingsButton(title: "Notifications…", tab: .notifications).buttonStyle(ConsoleButtonStyle(small: true))
        }
        if let at = task.schedule.times.first(where: { $0.every != .minutes })?.at { wake(at) }
        section("Script") {
            program("Before", \.before); program("After", \.after)
            Text("replica sync run “\(task.name)” --apply").font(Theme.mono(11)).foregroundStyle(Theme.t2).textSelection(.enabled)
        }
        if let p = task.schedule.problems.first { note(p.prefix(1).uppercased() + p.dropFirst() + ".", Theme.warn) }
    }
    /// macOS lets only an administrator set the Mac to wake.
    private func wake(_ at: String) -> some View {
        let p = at.split(separator: ":").compactMap { Int($0) }, m = p.count == 2 ? (p[0] * 60 + p[1] + 1437) % 1440 : 0
        let command = String(format: "sudo pmset repeat wakeorpoweron MTWRFSU %02d:%02d:00", m / 60, m % 60)
        return section("Wake the Mac") {
            note("Only an administrator can set that. In Terminal, once, for every day (it takes the place of any other repeated wake):")
            HStack {
                Text(command).font(Theme.mono(10)).foregroundStyle(Theme.t2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string) }.buttonStyle(ConsoleButtonStyle(small: true))
            }
        }
    }
    private func program(_ label: String, _ k: WritableKeyPath<SyncTask, String>) -> some View {
        row(label) {
            Text(task[keyPath: k].isEmpty ? "None" : (task[keyPath: k] as NSString).lastPathComponent).foregroundStyle(Theme.t2).lineLimit(1).help(task[keyPath: k])
            Button("Choose…") {
                let p = NSOpenPanel(); p.message = "A program or an executable script"
                if p.runModal() == .OK, let u = p.url { sync.change { $0[keyPath: k] = u.path } }
            }.buttonStyle(ConsoleButtonStyle(small: true))
            if !task[keyPath: k].isEmpty { remove("None") { sync.change { $0[keyPath: k] = "" } } }
        }
    }

    // MARK: Safety

    @ViewBuilder private var safety: some View {
        section("Archive") {
            number("Versions kept of a file", bind(\.manner.versions), 0...1000)
            number("For", bind(\.manner.days), 0...36500, "days")
            note("0: no limit. What a sync replaces or removes is kept in a hidden folder at the top of its side, then deleted for good at the end of a sync, once its time is up.")
        }
        section("Copies") {
            note("Every copy is read back (xxh128) before it takes its name.")
            number("Files at the same time", bind(\.manner.parallel), 1...32)
            check("Give way to other programs", bind(\.manner.gentle))
            check("Copy tags, comments and permissions", bind(\.manner.metadata))
        }
        section("Comparing") {
            check("Read files whole, even at the same path", bind(\.readWhole))
            note("Slow on a big library. Otherwise files at one path with one size and unchanged dates are taken as the same.")
        }
        section("Check") {
            pick("Read both sides and compare", bind(\.checkEvery), [(0, "Only by hand"), (7, "Every week"), (30, "Every month"), (91, "Every 3 months"), (365, "Every year")]
                 + ([0, 7, 30, 91, 365].contains(task.checkEvery) ? [] : [(task.checkEvery, "Every \(task.checkEvery) days")]))
            note("Changes nothing. By itself only while “Runs by itself” is on.")
        }
    }
}

struct SyncRemoveButton: View {
    let label: String, action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 20, height: 20).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(Theme.t2).help(label).accessibilityLabel(label)
    }
}

/// A field that hands its text over when it is left or Return is pressed, so that a plan is not made at every letter.
struct SyncField: View {
    @Binding var text: String
    var prompt = "", mono = false, submit: () -> Void = {}
    @State private var draft = ""
    @FocusState private var focused: Bool
    var body: some View {
        TextField("", text: $draft, prompt: Text(prompt)).textFieldStyle(.roundedBorder).font(mono ? Theme.mono(11) : Theme.ui(12)).focused($focused)
            .onAppear { draft = text }.onChange(of: text) { _, t in draft = t }
            .onSubmit { give(); submit() }.onChange(of: focused) { _, on in if !on { give() } }
    }
    private func give() { if draft != text { text = draft } }
}

/// Conditions on files, with groups inside the first level.
struct SyncRules: View {
    @Binding var group: SyncFilter.Group
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !group.isEmpty || depth > 0 {
                Picker("", selection: $group.match) {
                    Text("all of these hold").tag(SyncFilter.Match.all); Text("any of these holds").tag(SyncFilter.Match.any); Text("none of these holds").tag(SyncFilter.Match.none)
                }
                .labelsHidden().fixedSize()
            } else { Text("No rule: every file.").foregroundStyle(Theme.t2) }
            ForEach(Array(group.conditions.enumerated()), id: \.offset) { i, c in line(i, c) }
            ForEach(Array(group.groups.enumerated()), id: \.offset) { i, _ in
                HStack(alignment: .top, spacing: 4) {
                    AnyView(SyncRules(group: Binding(get: { group.groups.indices.contains(i) ? group.groups[i] : .init() }, set: { if group.groups.indices.contains(i) { group.groups[i] = $0 } }), depth: depth + 1))
                    SyncRemoveButton(label: "Remove this group") { group.groups.remove(at: i) }
                }
                .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(Theme.b1))
            }
            HStack {
                Button("Add a rule") { group.conditions.append(.init(.extension, .is, "mov, mkv")) }
                if depth == 0 { Button("Add a group") { group.groups.append(.init(.none, [.init(.name, .contains, "draft")])) } }
            }
            .buttonStyle(ConsoleButtonStyle(small: true))
        }
    }

    private func line(_ i: Int, _ c: SyncFilter.Condition) -> some View {
        func set(_ edit: (inout SyncFilter.Condition) -> Void) { guard group.conditions.indices.contains(i) else { return }; var x = group.conditions[i]; edit(&x); group.conditions[i] = x }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Picker("", selection: Binding(get: { c.field }, set: { f in set { $0.field = f; $0.op = f.ops[0]; $0.value = Self.example(f, f.ops[0]) } })) {
                    ForEach(SyncFilter.Field.allCases, id: \.self) { Text(Self.name($0)).tag($0) }
                }
                Picker("", selection: Binding(get: { c.op }, set: { o in set { if (o.rawValue + $0.op.rawValue).contains("days") { $0.value = Self.example($0.field, o) }; $0.op = o } })) {
                    ForEach(c.field.ops, id: \.self) { Text($0.rawValue.replacingOccurrences(of: "-", with: " ")).tag($0) }
                }
                SyncRemoveButton(label: "Remove this rule") { group.conditions.remove(at: i) }
            }
            .labelsHidden()
            SyncField(text: Binding(get: { c.value }, set: { v in set { $0.value = v } }), prompt: Self.example(c.field, c.op))
        }
    }
    static func name(_ f: SyncFilter.Field) -> String { f.rawValue.prefix(1).uppercased() + f.rawValue.dropFirst() }
    static func example(_ f: SyncFilter.Field, _ o: SyncFilter.Op) -> String {
        switch f {
        case .name: return "draft"
        case .folder: return "Films"
        case .extension: return "mov, mkv"
        case .tag: return "Red"
        case .size: return "200 GB"
        case .permissions: return "644"
        case .locked, .hidden: return "yes"
        case .modified, .created: return o == .inLastDays || o == .notInLastDays ? "30" : "2024-01-31"
        }
    }
}

/// One time of a schedule.
struct SyncTimeRow: View {
    @Binding var time: SyncSchedule.Time
    let remove: () -> Void
    /// The interface is in English; the week starts where the Mac says.
    private static let cal: Calendar = { var c = Calendar.current; let first = c.firstWeekday; c.locale = Locale(identifier: "en_GB"); c.firstWeekday = first; return c }()
    private enum Kind: String, CaseIterable { case minutes = "Every few minutes", day = "Every day", week = "Every week", month = "Every month, a date", nth = "Every month, a weekday", year = "Every year" }
    private var kind: Kind {
        switch time.every { case .minutes: .minutes; case .day: .day; case .week: .week; case .month: time.nth == nil ? .month : .nth; case .year: .year }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Picker("", selection: Binding(get: { kind }, set: change)) { ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.labelsHidden()
                Spacer(minLength: 0)
                if time.every == .minutes { number(Binding(get: { time.minutes ?? 15 }, set: { time.minutes = max(1, $0) })); Text("min") }
                else { DatePicker("", selection: clock, displayedComponents: .hourAndMinute).labelsHidden().datePickerStyle(.field).fixedSize() }
                SyncRemoveButton(label: "Remove this time", action: remove)
            }
            switch kind {
            case .week:
                HStack(spacing: 3) {
                    ForEach(week, id: \.self) { d in
                        let on = time.weekdays?.contains(d) == true
                        Button { var s = Set(time.weekdays ?? []); if on { s.remove(d) } else { s.insert(d) }; time.weekdays = s.sorted() } label: {
                            Text(Self.cal.shortWeekdaySymbols[d - 1]).font(Theme.ui(11)).foregroundStyle(on ? Theme.t1 : Theme.t2).frame(maxWidth: .infinity).frame(height: 24)
                                .background(RoundedRectangle(cornerRadius: 5).fill(on ? Theme.rgb(0x3A3350) : Theme.b1)).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            case .month: HStack { Text("Day"); number(day); Text("or the last").foregroundStyle(Theme.t2) }
            case .nth:
                HStack {
                    Picker("", selection: Binding(get: { time.nth ?? 1 }, set: { time.nth = $0 })) { Text("First").tag(1); Text("Second").tag(2); Text("Third").tag(3); Text("Fourth").tag(4); Text("Last").tag(-1) }
                    Picker("", selection: Binding(get: { time.weekdays?.first ?? 2 }, set: { time.weekdays = [$0] })) { ForEach(week, id: \.self) { Text(Self.cal.weekdaySymbols[$0 - 1]).tag($0) } }
                }.labelsHidden()
            case .year:
                HStack {
                    number(day)
                    Picker("", selection: Binding(get: { time.month ?? 1 }, set: { time.month = $0 })) { ForEach(1...12, id: \.self) { Text(Self.cal.monthSymbols[$0 - 1]).tag($0) } }.labelsHidden()
                }
            default: EmptyView()
            }
        }
        .padding(8).background(RoundedRectangle(cornerRadius: 6).fill(Theme.b3))
    }

    private var week: [Int] { (0..<7).map { ($0 + Self.cal.firstWeekday - 1) % 7 + 1 } }
    private var day: Binding<Int> { Binding(get: { time.day ?? 1 }, set: { time.day = min(31, max(1, $0)) }) }
    private func number(_ v: Binding<Int>) -> some View { TextField("", value: v, format: .number).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 46) }
    private var clock: Binding<Date> {
        Binding(get: {
            let p = (time.at ?? "02:00").split(separator: ":").compactMap { Int($0) }
            return Self.cal.date(bySettingHour: p.first ?? 2, minute: p.count > 1 ? p[1] : 0, second: 0, of: Date()) ?? Date()
        }, set: { d in let c = Self.cal.dateComponents([.hour, .minute], from: d); time.at = String(format: "%02d:%02d", c.hour ?? 2, c.minute ?? 0) })
    }
    private func change(_ k: Kind) {
        let at = time.at ?? "02:00"
        switch k {
        case .minutes: time = .init(every: .minutes, minutes: 15)
        case .day: time = .init(every: .day, at: at)
        case .week: time = .init(every: .week, at: at, weekdays: [2])
        case .month: time = .init(every: .month, at: at, day: 1)
        case .nth: time = .init(every: .month, at: at, weekdays: [2], nth: 1)
        case .year: time = .init(every: .year, at: at, day: 1, month: 1)
        }
    }
}
