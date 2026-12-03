import SwiftUI
import ReplicaCloud

/// Add (or edit) a cloud destination: an account, a folder on it, and how copies there are checked.
struct CloudDestinationSheet: View {
    @EnvironmentObject var model: OffloadModel
    @Environment(\.dismiss) private var dismiss
    var editing: DestinationConfig?
    /// Added from OFFLOAD: the open project uses it too.
    var toProject = true

    @State private var remote = ""
    @State private var path = ""
    @State private var name = ""
    @State private var verification = CloudVerification.readBack
    @State private var transfers = 4
    @State private var bandwidth = ""
    @State private var addingAccount = false
    @State private var browsing = false
    @State private var checking = false
    @State private var checkText: String?
    @State private var checkOK = false

    var account: CloudRemote? { model.cloudAccounts.first { $0.name == remote } }
    var service: CloudService? { account.flatMap { a in CloudService.all.first { $0.type == a.type } } }
    var target: CloudTarget { CloudTarget(remote: remote, path: path.trimmingCharacters(in: .whitespaces)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editing == nil ? "Add a cloud destination" : "Cloud destination").font(Theme.ui(15, .semibold))
            Text("Each card goes there from its sealed copy on a drive, beside the next offloads: the card can go back to camera as soon as the drives are sealed. S3, Google Drive, OneDrive, Dropbox, Nextcloud, SFTP, FTP, iCloud Drive… anything rclone reaches.")
                .font(Theme.ui(11.5)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
            if model.cloudAccounts.isEmpty, let s = model.cloudStatus, !s.hasPrefix("rclone ") {
                Text(s).font(Theme.ui(11)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
            }
            Form {
                HStack {
                    Picker("Account", selection: $remote) {
                        Text("Choose…").tag("")
                        ForEach(model.cloudAccounts) { a in Text("\(a.name) · \(a.type)").tag(a.name) }
                    }
                    .disabled(editing != nil)
                    if editing == nil { Button("New account…") { addingAccount = true } }
                }
                HStack {
                    TextField("Folder", text: $path, prompt: Text(service?.pathHint ?? "bucket/folder"))
                    if editing == nil {
                        Button("Browse…") { browsing = true }.disabled(remote.isEmpty)
                            .help("Look through the account's folders and pick one")
                    }
                }
                .disabled(editing != nil)
                TextField("Name", text: $name, prompt: Text(remote.isEmpty ? "WASABI" : remote))
                Picker("Check", selection: $verification) {
                    Text("Download every file again (sealed)").tag(CloudVerification.readBack)
                    Text("Provider's checksum, no download (verified)").tag(CloudVerification.provider)
                }
                .pickerStyle(.radioGroup)
                Stepper("Files at the same time: \(transfers)", value: $transfers, in: 1...32)
                TextField("Bandwidth limit", text: $bandwidth, prompt: Text("none — 20M, or 08:00,5M 19:00,off"))
            }
            .formStyle(.grouped)
            .sheet(isPresented: $browsing) {
                let provider = model.rclone, account = remote
                CloudFolderBrowser(remote: account, start: path, load: { folder in
                    try await Task.detached {
                        try CloudAccounts(rclone: try provider.get()).folders(in: CloudTarget(remote: account, path: folder))
                    }.value
                }) { chosen in path = chosen }
            }
            Text(verificationNote).font(Theme.ui(10.5)).foregroundStyle(verification == .readBack ? Theme.t3 : Theme.warn)
                .fixedSize(horizontal: false, vertical: true)
            if let n = service?.note, !n.isEmpty {
                Text(n).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
            }
            Text("Each card lands in \(target.appending(model.templatePreview(.offload)).rcloneSpec)")
                .font(Theme.mono(10)).foregroundStyle(Theme.t3).lineLimit(2).truncationMode(.middle)
            HStack {
                if checking { ProgressView().controlSize(.small); Text("Reaching the folder…").foregroundStyle(Theme.t2) }
                else if let t = checkText { Text(t).foregroundStyle(checkOK ? Theme.ok : Theme.error).lineLimit(3) }
                Spacer()
                Button("Check") { check() }.disabled(remote.isEmpty || checking)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(editing == nil ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction).disabled(remote.isEmpty || target.problem != nil)
            }
            .font(Theme.ui(11.5))
        }
        .padding(20)
        .frame(width: 520)
        .sheet(isPresented: $addingAccount) {
            CloudAccountSheet(onFolder: { bucket in if path.trimmingCharacters(in: .whitespaces).isEmpty { path = bucket } }) { created in
                remote = created; model.refreshCloudAccounts()
            }
            .environmentObject(model)
        }
        .onAppear {
            model.refreshCloudAccounts()
            if let d = editing, let c = d.cloud {
                remote = c.remote; path = c.path; name = d.name; verification = c.verification
                transfers = c.transfers; bandwidth = c.bandwidthLimit
            }
        }
    }

    var verificationNote: String {
        verification == .readBack
            ? "Every file is downloaded again and hashed, like a read-back on a drive; only then is the folder sealed with an ASC MHL. It doubles the traffic (and the egress bill on AWS)."
            : "The checksum the service keeps (\(service.map { $0.providerHash.isEmpty ? "none: every file is read back" : $0.providerHash } ?? "MD5, SHA-1, QuickXorHash…")) is compared with the drive copy. Nothing is downloaded: verified by the provider, not sealed."
    }

    func check() {
        checking = true
        checkText = nil
        let t = target, provider = model.rclone
        Task.detached {
            let r = Result { try CloudAccounts(rclone: try provider.get()).check(t) }
            await MainActor.run {
                checking = false
                switch r {
                case .success(let n): checkOK = true; checkText = n == 0 ? "Reached. The folder is empty or not created yet." : "Reached: \(n) item\(n == 1 ? "" : "s") at the top."
                case .failure(let e): checkOK = false; checkText = "\(e)"
                }
            }
        }
    }

    func save() {
        let bw = bandwidth.trimmingCharacters(in: .whitespaces)
        if let d = editing {
            model.updateCloudDestination(d.id) { c in c.verification = verification; c.transfers = transfers; c.bandwidthLimit = bw }
            if let i = model.settings.destinations.firstIndex(where: { $0.id == d.id }), !name.trimmingCharacters(in: .whitespaces).isEmpty {
                model.settings.destinations[i].name = name.trimmingCharacters(in: .whitespaces)
            }
            dismiss()
            return
        }
        let shown = name.trimmingCharacters(in: .whitespaces).isEmpty ? remote.uppercased() : name.trimmingCharacters(in: .whitespaces)
        if model.addCloudDestination(remote: remote, path: target.path, name: shown, verification: verification,
                                     transfers: transfers, bandwidthLimit: bw, toProject: toProject) != nil {
            dismiss()
        }
    }
}

/// Add a cloud account to AlphaReplica's (encrypted) rclone config: a known service with its few
/// settings, or any rclone backend; then whatever rclone still asks (browser sign-in, a code…); then
/// one test of the account (its top listed, the bucket if one was given), in plain words, before it
/// counts as added.
struct CloudAccountSheet: View {
    @EnvironmentObject var model: OffloadModel
    @Environment(\.dismiss) private var dismiss
    let onCreated: (String) -> Void
    /// The bucket the operator gave (bucket services): offered as the destination's folder.
    var onFolder: ((String) -> Void)?

    static let other = "other"
    @State private var serviceID = "wasabi"
    @State private var name = "wasabi"
    @State private var nameEdited = false
    @State private var values: [String: String] = [:]
    @State private var flags: [String: Bool] = [:]
    @State private var backends: [RcloneBackend] = []
    @State private var backendName = ""
    @State private var showAdvanced = false

    @State private var busy: String?
    @State private var question: RemoteQuestion?
    @State private var answer = ""
    @State private var error: String?
    @State private var created = false
    @State private var cancel: CancelToken?
    /// rclone states AlphaReplica answered itself: asked again (with an error), they go to the operator.
    @State private var autoAnswered: Set<String> = []
    /// The account exists and is being tested (once, never again by itself).
    @State private var testing = false
    @State private var result: AccountCheck?
    @State private var writing = false
    @State private var writeResult: AccountCheck?

    /// Snapshots only: the service chosen just after the sheet appears, as an operator would.
    var switchTo: String?

    init(initialService: String = "wasabi", initialName: String? = nil, switchTo: String? = nil,
         question: RemoteQuestion? = nil, values: [String: String] = [:], testing: Bool = false, result: AccountCheck? = nil,
         onFolder: ((String) -> Void)? = nil, onCreated: @escaping (String) -> Void) {
        self.onCreated = onCreated
        self.onFolder = onFolder
        self.switchTo = switchTo
        _question = State(initialValue: question)
        _answer = State(initialValue: question?.option.defaultValue ?? "")
        _serviceID = State(initialValue: initialService)
        _name = State(initialValue: initialName ?? initialService)
        _nameEdited = State(initialValue: initialName != nil)
        _values = State(initialValue: values)
        _testing = State(initialValue: testing)
        _result = State(initialValue: result)
    }

    var service: CloudService? { CloudService.named(serviceID) }
    var backend: RcloneBackend? { backends.first { $0.name == backendName } }
    var rcloneType: String { service?.type ?? backendName }
    var usesBuckets: Bool { ["s3", "b2", "azureblob"].contains(rcloneType) }
    var bucket: String { service?.bucket(values) ?? "" }
    /// Showing the form (or rclone's question), not the test.
    var setting: Bool { !testing && result == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New cloud account").font(Theme.ui(15, .semibold))
            Group {
                if testing { testingView }
                else if let r = result { resultView(r) }
                else if let q = question, busy == nil { questionView(q) }
                else { form }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            if setting, let e = error {
                Text(e).font(Theme.ui(11)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if setting, question == nil, busy == nil {
                if let hint = missingHint {
                    Text(hint).font(Theme.ui(11)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
                } else if let a = service?.advice(values) {
                    Text(a).font(Theme.ui(11)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                if let b = busy { ProgressView().controlSize(.small); Text(b).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true) }
                Spacer()
                buttons
            }
            .font(Theme.ui(11.5))
        }
        .padding(20)
        // One height for every service: macOS sizes a sheet once, when it opens, so a sheet that
        // opened on Wasabi and was switched to Google Drive used to squeeze the Drive fields out of
        // sight. The fields keep their height; the notes below them scroll if they must.
        .frame(width: 540, height: 620)
        .task {
            guard let s = switchTo else { return }
            try? await Task.sleep(for: .milliseconds(700))
            serviceID = s
        }
    }

    @ViewBuilder var buttons: some View {
        if testing {
            Button("Cancel") { abandon() }.keyboardShortcut(.cancelAction)
        } else if let r = result {
            if r.works {
                Button("Remove") { abandon() }.disabled(busy != nil || writing)
                    .help("Remove this account from AlphaReplica")
                Button(r.hostKey == nil ? "Done" : "Trust and finish") { finish() }.keyboardShortcut(.defaultAction).disabled(busy != nil || writing)
            } else {
                Button("Remove") { abandon() }.keyboardShortcut(.cancelAction).disabled(busy != nil)
                Button("Keep anyway") { finish() }.disabled(busy != nil)
                    .help("Keep the account as it is; a copy to it may fail the same way")
                Button("Change settings") { changeSettings() }.keyboardShortcut(.defaultAction).disabled(busy != nil)
            }
        } else {
            Button("Cancel") { abandon() }.keyboardShortcut(.cancelAction)
            if question == nil {
                Button("Create") { create() }.keyboardShortcut(.defaultAction).disabled(busy != nil || !canCreate)
            } else {
                Button("Continue") { reply(answer) }.keyboardShortcut(.defaultAction).disabled(busy != nil)
            }
        }
    }

    // MARK: Form

    var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            Form {
                Picker("Service", selection: $serviceID) {
                    ForEach(CloudService.all) { s in Text(s.title).tag(s.id) }
                    Divider()
                    Text("Other service…").tag(Self.other)
                }
                .onChange(of: serviceID) { _, v in
                    values = [:]; flags = [:]; error = nil
                    if !nameEdited { name = v == Self.other ? backendName : v }
                    if v == Self.other && backends.isEmpty { loadBackends() }
                }
                TextField("Account name", text: Binding(get: { name }, set: { if $0 != name { name = $0; nameEdited = true } }), prompt: Text("wasabi-cobalt"))
                if let s = service {
                    ForEach(s.visibleFields(values)) { f in field(f, of: s) }
                } else {
                    Picker("Backend", selection: $backendName) {
                        Text("Choose…").tag("")
                        ForEach(backends) { b in Text(b.description).tag(b.name) }
                    }
                    .onChange(of: backendName) { _, v in values = [:]; if !nameEdited { name = v } }
                    if let b = backend {
                        ForEach(b.options.filter { showAdvanced || !$0.advanced }) { o in optionField(o) }
                        Toggle("Show advanced settings", isOn: $showAdvanced)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(height: formHeight)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let s = service {
                        if s.browserSignIn { note("Signing in opens your browser; AlphaReplica waits until you are done.") }
                        if !s.note.isEmpty { note(s.note) }
                        ForEach(s.visibleFields(values).filter { !$0.help.isEmpty }) { f in note("\(f.label): \(f.help)") }
                    }
                    note("After Create, AlphaReplica tests the account once. Accounts are kept in AlphaReplica's own rclone config, encrypted with a password in your login keychain.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 40, maxHeight: .infinity)
        }
    }

    /// The form's height for its rows (about 37 pt each, plus the grouped style's margins). Fixed, so
    /// no field is ever squeezed out of sight. Up to 9 rows: the most a built-in service shows is 8
    /// (SFTP; FTP with FTPS; Scaleway and OVHcloud with an unlisted region); an "Other service"
    /// backend with more options scrolls within that.
    var formHeight: CGFloat {
        let rows: Int
        if let s = service { rows = 2 + s.visibleFields(values).count }
        else if let b = backend { rows = 4 + b.options.filter { showAdvanced || !$0.advanced }.count }
        else { rows = 3 }
        return CGFloat(min(rows, Self.maxRows)) * 37 + 42
    }

    static let maxRows = 9

    func note(_ s: String) -> some View {
        Text(s).font(Theme.ui(10.5)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder func field(_ f: CloudService.Field, of s: CloudService) -> some View {
        let binding = Binding(get: { values[f.key] ?? "" }, set: { values[f.key] = $0 })
        switch f.kind {
        case .text: TextField(f.label + (f.optional ? " (optional)" : ""), text: binding, prompt: Text(f.placeholder))
        case .secret: SecureField(f.label + (f.optional ? " (optional)" : ""), text: binding, prompt: Text(f.placeholder))
        case .toggle: Toggle(f.label, isOn: Binding(get: { flags[f.key] ?? false }, set: { flags[f.key] = $0 }))
        case .choice(let choices):
            Picker(f.label, selection: Binding(get: { s.value(f.key, in: values) }, set: { values[f.key] = $0 })) {
                ForEach(choices) { c in Text(c.label).tag(c.value) }
            }
        }
    }

    @ViewBuilder func optionField(_ o: RcloneOption) -> some View {
        let binding = Binding(get: { values[o.name] ?? "" }, set: { values[o.name] = $0 })
        let label = o.name + (o.required ? "" : " (optional)")
        if o.exclusive && !o.examples.isEmpty {
            Picker(label, selection: binding) {
                Text(o.defaultValue.isEmpty ? "—" : "default (\(o.defaultValue))").tag("")
                ForEach(o.examples, id: \.self) { e in Text(e.help.isEmpty ? e.value : "\(e.value) — \(e.help.prefix(60))").tag(e.value) }
            }
            .help(o.help)
        } else if o.isPassword {
            SecureField(label, text: binding).help(o.help)
        } else {
            TextField(label, text: binding, prompt: Text(o.defaultValue)).help(o.help)
        }
    }

    var canCreate: Bool { missingHint == nil }

    /// Why Create is greyed out, or nil when it is not.
    var missingHint: String? {
        if name.isEmpty { return "Give the account a name." }
        if !CloudTarget.isValidRemoteName(name) { return "Account name: \(CloudTarget.remoteNameRule)." }
        var missing: [String]
        if let s = service {
            missing = s.missing(values).map(\.label)
            if missing.isEmpty, let p = s.problem(values, flags: flags) { return p }
        } else if let b = backend {
            missing = b.options.filter { $0.required && !$0.advanced && $0.defaultValue.isEmpty && (values[$0.name] ?? "").isEmpty }
                .map(\.name)
        } else {
            return "Choose a backend."
        }
        return missing.isEmpty ? nil : "Still needed: " + missing.joined(separator: ", ") + "."
    }

    // MARK: Question

    var heading: String { "Setting up \(name)" + (service.map { " · \($0.title)" } ?? "") }

    /// What rclone still needs, in plain words: the question, what the answers mean, then the answers
    /// right under it (a list to pick from, or a field to type in).
    func questionView(_ q: RemoteQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(heading).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.t3)
            longText(q.title, font: Theme.ui(13, .semibold), color: Theme.t1)
            if !q.detail.isEmpty { longText(q.detail, font: Theme.ui(11), color: Theme.t2) }
            if !q.error.isEmpty { Text(q.error).font(Theme.ui(11)).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true) }
            let choices = q.choices
            if !choices.isEmpty {
                let picker = Picker("Answer", selection: $answer) {
                    ForEach(choices, id: \.self) { c in Text(c.detail.isEmpty ? c.label : "\(c.label)   \(c.detail)").tag(c.value) }
                }
                .pickerStyle(.radioGroup).labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                if choices.count > 8 { ScrollView { picker }.frame(maxHeight: 240) } else { picker }
            } else if q.option.isPassword {
                SecureField("Answer", text: $answer).labelsHidden().frame(maxWidth: 320)
            } else {
                HStack {
                    TextField("Answer", text: $answer, prompt: Text(q.option.defaultValue)).labelsHidden().frame(maxWidth: 320)
                    if !q.option.examples.isEmpty {
                        Menu("Suggestions") {
                            ForEach(q.option.examples, id: \.self) { e in Button(e.help.isEmpty ? e.value : "\(e.help) (\(e.value))") { answer = e.value } }
                        }
                        .fixedSize()
                    }
                }
            }
        }
    }

    /// Short text as it is; a long one (rclone's help can run to pages) in its own scroll area.
    @ViewBuilder func longText(_ s: String, font: Font, color: Color) -> some View {
        let text = Text(s).font(font).foregroundStyle(color).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        if s.count > 500 { ScrollView { text }.frame(maxHeight: 150) } else { text }
    }

    // MARK: Test

    var testingView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(heading).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.t3)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Testing the account…").font(Theme.ui(13, .semibold)).foregroundStyle(Theme.t1)
            }
            note("AlphaReplica lists the account's top once\(bucket.isEmpty ? "" : ", then the \(rcloneType == "azureblob" ? "container" : "bucket") “\(bucket)”"). Nothing is written. A wrong address or key answers within seconds; no answer stops the test after \(Int(CloudAccounts.checkTimeout)) s.")
        }
    }

    func resultView(_ r: AccountCheck) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(heading).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.t3)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: r.works ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundStyle(r.works ? Theme.ok : Theme.error)
                longText(r.message, font: Theme.ui(13, .semibold), color: Theme.t1)
            }
            if !r.works, !r.detail.isEmpty, r.detail != r.message {
                Text("rclone: " + r.detail).font(Theme.mono(10)).foregroundStyle(Theme.t3).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled).lineLimit(6)
            }
            if let key = r.hostKey, r.works {
                VStack(alignment: .leading, spacing: 4) {
                    Text("The server's identity").font(Theme.ui(11.5, .semibold)).foregroundStyle(Theme.t1)
                    Text(key).font(Theme.mono(11)).foregroundStyle(Theme.t1).textSelection(.enabled)
                    note("Compare it with the fingerprint the server's administrator gives you (ssh-keygen -lf of the server's host key). “Trust and finish” keeps it: from now on a server with another key is refused. If they differ, remove the account.")
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.b2))
            }
            if !r.works {
                note("Change settings removes this half-made account and takes you back to the form, filled in, to correct it and test again. Keep anyway keeps the account as it is.")
            }
            if r.works, service?.canTestWrite ?? true {
                Divider()
                let needsBucket = usesBuckets && bucket.isEmpty
                HStack(spacing: 8) {
                    Button("Test writing a file") { testWrite() }.disabled(writing || needsBucket || busy != nil)
                    if writing { ProgressView().controlSize(.small) }
                }
                note(needsBucket ? "Writing is tested in a bucket: give one in the form to test it."
                                 : "Optional: writes a small test file at the \(usesBuckets ? "bucket's top" : "account's top"), reads it back, then deletes it.")
                if let w = writeResult {
                    Text(w.message).font(Theme.ui(11.5)).foregroundStyle(w.works ? Theme.ok : Theme.error).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: Flow

    func loadBackends() {
        let provider = model.rclone
        Task.detached {
            let r = Result { try CloudAccounts(rclone: try provider.get()).backends() }
            await MainActor.run {
                switch r {
                case .success(let b): backends = b
                case .failure(let e): error = "\(e)"
                }
            }
        }
    }

    func parameters() -> (type: String, params: [String: String]) {
        if let s = service {
            var v = values
            for (k, on) in flags where on { v[k] = "true" }
            return (s.type, s.parameters(v))
        }
        return (backendName, values.filter { !$0.value.isEmpty })
    }

    func create() {
        error = nil
        busy = "Creating \(name)…"
        let (type, params) = parameters()
        let n = name, provider = model.rclone, token = CancelToken()
        cancel = token
        autoAnswered = []
        Task.detached {
            let r = Result { try CloudAccounts(rclone: try provider.get()).create(name: n, type: type, parameters: params, cancel: token) }
            await MainActor.run {
                // Only an account this sheet made may be removed when the operator cancels (never one that
                // already had this name).
                if case .success = r { created = true }
                handle(r)
            }
        }
    }

    func reply(_ value: String) {
        guard let q = question else { return }
        error = nil
        busy = q.isBrowserSignIn ? "Finish signing in in your browser. AlphaReplica waits for it." : "Finishing \(name)…"
        let provider = model.rclone, token = cancel ?? CancelToken()
        cancel = token
        Task.detached {
            let r = Result { try CloudAccounts(rclone: try provider.get()).answer(q, with: value, cancel: token) }
            await MainActor.run { handle(r) }
        }
    }

    func handle(_ r: Result<RemoteQuestion?, Error>) {
        busy = nil
        switch r {
        case .success(let next?):
            question = next
            answer = next.option.defaultValue
            // The browser sign-in needs no typing (say yes and wait for the browser), and what the form
            // already settled (My Drive or a shared drive) is not asked again. A state rclone asks a
            // second time goes to the operator, with rclone's reason.
            let automatic = service?.automaticAnswer(to: next, flags: flags) ?? (next.isBrowserSignIn ? "true" : nil)
            if let a = automatic, !autoAnswered.contains(next.state) {
                autoAnswered.insert(next.state)
                reply(a)
            }
        case .success(nil):
            question = nil
            runCheck()
        case .failure(let e):
            if e is CancellationError { return }
            error = "\(e)"
            // A refused first step leaves nothing; a refused later step leaves a half-made account: removed.
            if question != nil { cleanUp() }
            question = nil
        }
    }

    /// The account is made: test it once. SFTP pins the server's key on this first connection.
    func runCheck() {
        testing = true
        result = nil
        writeResult = nil
        let n = name, type = rcloneType, b = bucket, provider = model.rclone, token = cancel ?? CancelToken()
        cancel = token
        Task.detached {
            let r = Result { try CloudAccounts(rclone: try provider.get()).checkAccount(n, type: type, bucket: b, pinHostKey: true, cancel: token) }
            await MainActor.run {
                guard testing else { return }
                testing = false
                switch r {
                case .success(let c): result = c
                case .failure(let e):
                    if e is CancellationError { return }
                    result = AccountCheck(verdict: .fails, message: "\(e)")
                }
            }
        }
    }

    func testWrite() {
        writing = true
        writeResult = nil
        let n = name, type = rcloneType, folder = usesBuckets ? bucket : "", provider = model.rclone, token = cancel ?? CancelToken()
        cancel = token
        Task.detached {
            let r = Result { try CloudAccounts(rclone: try provider.get()).testWrite(n, type: type, folder: folder, cancel: token) }
            await MainActor.run {
                writing = false
                switch r {
                case .success(let c): writeResult = c
                case .failure(let e):
                    if e is CancellationError { return }
                    writeResult = AccountCheck(verdict: .fails, message: "\(e)")
                }
            }
        }
    }

    /// Back to the form, filled in: the half-made account is removed first, so Create makes it again.
    func changeSettings() {
        busy = "Removing \(name)…"
        let n = name, provider = model.rclone
        Task.detached {
            try? CloudAccounts(rclone: try provider.get()).delete(n)
            await MainActor.run {
                busy = nil
                created = false
                result = nil
                writeResult = nil
                question = nil
                autoAnswered = []
            }
        }
    }

    func finish() {
        onCreated(name)
        if !bucket.isEmpty { onFolder?(bucket) }
        dismiss()
    }

    func abandon() {
        cancel?.cancel()
        testing = false
        if created { cleanUp() }
        dismiss()
    }

    func cleanUp() {
        let n = name, provider = model.rclone
        created = false
        Task.detached { try? CloudAccounts(rclone: try provider.get()).delete(n) }
    }
}

/// Settings › Cloud: how many uploads run together, rclone, and the accounts.
struct CloudSettings: View {
    @EnvironmentObject var model: OffloadModel
    @State private var managing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(title: "Cloud", note: "\(model.cloudAccounts.count) account\(model.cloudAccounts.count == 1 ? "" : "s")")
            Stepper("Uploads at the same time: \(model.settings.cloudUploadsAtOnce)", value: $model.settings.cloudUploadsAtOnce, in: 1...6)
                .padding(.horizontal, 12).padding(.vertical, 2)
            Text("They run beside the offloads, from the sealed drive copies. Each one sends several files at once (set per destination).")
                .font(Theme.ui(10.5)).foregroundStyle(Theme.t3).padding(.horizontal, 12).padding(.top, 3).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 6) {
                let exe = model.rclone.executable
                Image(systemName: exe != nil ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(exe != nil ? Theme.ok : Theme.t3).font(.system(size: 10))
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.cloudStatus ?? "rclone").font(Theme.ui(11, .medium)).foregroundStyle(Theme.t1).lineLimit(3)
                    Text(exe.map { $0.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") } ?? "not found — it ships inside AlphaReplica.app (scripts/fetch-rclone.sh for a build from source)")
                        .font(Theme.mono(9.5)).foregroundStyle(Theme.t3).lineLimit(2).truncationMode(.middle)
                }
            }
            .padding(.horizontal, 12).padding(.top, 8)
            Button("Cloud accounts…") { managing = true }.buttonStyle(ConsoleButtonStyle(small: true)).padding(.horizontal, 12).padding(.top, 8)
        }
        .font(Theme.ui(11.5))
        .onAppear { if model.cloudStatus == nil { model.refreshCloudAccounts() } }
        .sheet(isPresented: $managing) { CloudAccountsSheet().environmentObject(model) }
    }
}

/// The accounts in AlphaReplica's rclone config: add, remove.
struct CloudAccountsSheet: View {
    @EnvironmentObject var model: OffloadModel
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var removing: CloudRemote?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cloud accounts").font(Theme.ui(15, .semibold))
            Text("Kept in AlphaReplica's own rclone config (~/Library/Application Support/AlphaReplica/rclone.conf), encrypted with a password in your login keychain. `replica cloud config` opens rclone's full setup on the same accounts.")
                .font(Theme.ui(11)).foregroundStyle(Theme.t2).fixedSize(horizontal: false, vertical: true)
            if model.cloudAccounts.isEmpty {
                Text(model.cloudStatus.map { $0.hasPrefix("rclone ") ? "No account yet." : $0 } ?? "Reading…")
                    .font(Theme.ui(11.5)).foregroundStyle(Theme.t3).padding(.vertical, 12)
            }
            ForEach(model.cloudAccounts) { a in
                let used = model.settings.destinations.filter { $0.cloud?.remote == a.name }.map(\.name)
                HStack {
                    Text(a.name).font(Theme.mono(12, .medium))
                    Text(a.type).font(Theme.ui(11)).foregroundStyle(Theme.t3)
                    if !used.isEmpty { Text("used by \(used.joined(separator: ", "))").font(Theme.ui(10.5)).foregroundStyle(Theme.t3) }
                    Spacer()
                    Button("Remove") { removing = a }.buttonStyle(ConsoleButtonStyle(small: true)).disabled(!used.isEmpty)
                        .help(used.isEmpty ? "Remove this account and its credentials" : "Remove the destinations that use it first")
                }
                .padding(.vertical, 3)
            }
            if let e = error { Text(e).font(Theme.ui(11)).foregroundStyle(Theme.error) }
            HStack {
                Button("New account…") { adding = true }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { model.refreshCloudAccounts() }
        .sheet(isPresented: $adding) { CloudAccountSheet { _ in model.refreshCloudAccounts() }.environmentObject(model) }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                guard let r = removing else { return }
                let provider = model.rclone
                Task.detached {
                    let res = Result { try CloudAccounts(rclone: try provider.get()).delete(r.name) }
                    await MainActor.run {
                        if case .failure(let e) = res { error = "\(e)" }
                        model.refreshCloudAccounts()
                    }
                }
            }
        } message: { Text("Its credentials leave AlphaReplica's accounts file. Nothing in the cloud is touched.") }
    }
}

