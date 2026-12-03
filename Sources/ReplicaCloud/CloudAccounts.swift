import Foundation

/// A remote of AlphaReplica's rclone config: one cloud account or server.
public struct CloudRemote: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var name: String
    public var type: String
    public var description: String
    public var id: String { name }
}

/// One setting rclone asks for, from `rclone config providers` (a form field) or from its config
/// state machine (a question during setup: sign in with the browser, a two-factor code, which drive…).
public struct RcloneOption: Sendable, Equatable, Identifiable {
    public struct Example: Sendable, Equatable, Hashable { public var value: String; public var help: String }
    public var name: String
    public var help: String
    public var defaultValue: String
    public var examples: [Example]
    public var required: Bool
    public var isPassword: Bool
    public var advanced: Bool
    /// Only one of the examples is allowed.
    public var exclusive: Bool
    /// "bool", "string", "int", "SizeSuffix"…
    public var type: String
    /// For S3-like backends: the providers this option applies to ("AWS,Wasabi"; "!AWS"; empty: all).
    public var provider: String
    public var id: String { name }

    public init(json o: [String: Any]) {
        name = o["Name"] as? String ?? ""
        help = (o["Help"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        defaultValue = (o["DefaultStr"] as? String) ?? (o["Default"].map { "\($0)" } ?? "")
        if defaultValue == "<nil>" { defaultValue = "" }
        examples = (o["Examples"] as? [[String: Any]] ?? []).map { Example(value: "\($0["Value"] ?? "")", help: $0["Help"] as? String ?? "") }
        required = o["Required"] as? Bool ?? false
        isPassword = o["IsPassword"] as? Bool ?? false
        advanced = o["Advanced"] as? Bool ?? false
        exclusive = o["Exclusive"] as? Bool ?? false
        type = o["Type"] as? String ?? "string"
        provider = o["Provider"] as? String ?? ""
        if (o["Hide"] as? Int ?? 0) != 0 { advanced = true }
    }

    /// Whether the option concerns an S3-like `provider` (rclone's "AWS,Wasabi" / "!AWS" lists).
    public func applies(toProvider p: String) -> Bool {
        let list = provider.trimmingCharacters(in: .whitespaces)
        guard !list.isEmpty, !p.isEmpty else { return true }
        if list.hasPrefix("!") { return !list.dropFirst().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.contains(p) }
        return list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.contains(p)
    }
}

/// A backend rclone offers (`rclone config providers`).
public struct RcloneBackend: Sendable, Identifiable {
    public var name: String
    public var description: String
    public var options: [RcloneOption]
    public var id: String { name }
}

/// rclone needs an answer to go on setting up a remote.
public struct RemoteQuestion: Sendable, Equatable {
    public var remote: String
    public var state: String
    public var option: RcloneOption
    /// What rclone said about the previous answer, if it refused it.
    public var error: String
    /// rclone opens the browser to sign in when this is answered "true" and waits for it.
    public var isBrowserSignIn: Bool { option.name == "config_is_local" }

    public init(remote: String, state: String, option: RcloneOption, error: String = "") {
        self.remote = remote; self.state = state; self.option = option; self.error = error
    }

    /// One answer offered.
    public struct Choice: Sendable, Equatable, Hashable {
        public var value: String
        /// What the operator reads ("Yes", a shared drive's name…).
        public var label: String
        /// The value itself when the label is not it (a drive's ID), else empty.
        public var detail: String
    }

    /// The question in plain words for the ones AlphaReplica knows; rclone's own text otherwise.
    public var title: String { Self.known[option.name]?.title ?? option.help }

    /// Under a known question: what the answers mean, then rclone's own words (they carry its
    /// specifics: the drive's ID, its type). Empty otherwise (the title is already rclone's text).
    public var detail: String {
        guard let k = Self.known[option.name] else { return "" }
        return [k.note, option.help].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// A yes-or-no question (rclone's "true"/"false").
    public var isYesNo: Bool { option.type == "bool" || Set(option.examples.map(\.value)) == ["true", "false"] }

    /// The answers to pick from (empty: the answer is typed).
    public var choices: [Choice] {
        if isYesNo { return [Choice(value: "true", label: "Yes", detail: ""), Choice(value: "false", label: "No", detail: "")] }
        guard option.exclusive else { return [] }
        return option.examples.map { e in
            e.help.isEmpty || e.help == e.value ? Choice(value: e.value, label: e.value, detail: "")
                                                : Choice(value: e.value, label: e.help, detail: e.value)
        }
    }

    /// rclone's setup questions AlphaReplica can put plainly (Google Drive, OneDrive, iCloud).
    static let known: [String: (title: String, note: String)] = [
        "config_is_local": ("Sign in with your browser?", ""),
        "config_change_team_drive": ("Use a shared drive?",
                                     "No: the account is My Drive, or the folder you gave. Yes: choose one of your shared drives next."),
        "config_team_drive": ("Which shared drive?", "The account will be this shared drive."),
        "config_type": ("What should this account reach?", ""),
        "config_driveid": ("Which drive?", ""),
        "config_drive_ok": ("Is this the right drive?", ""),
        "config_2fa": ("Two-factor code", "Type the code your devices show."),
    ]
}

/// AlphaReplica's cloud accounts: the remotes of its own rclone config, encrypted with a password
/// from the login keychain. Created from the app (or `replica cloud add`), never from a file the
/// operator has to edit.
public final class CloudAccounts {
    public let rclone: Rclone

    public init(rclone: Rclone) { self.rclone = rclone }

    /// Make sure the config file exists and opens with `rclone.config.password`. A new one is created
    /// encrypted (mode 0600). One that exists but does not open with that password is never touched:
    /// the error says so, and the accounts in it stay as they are.
    public static func prepare(_ rclone: Rclone) throws {
        guard let url = rclone.config.url else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
                throw CloudError.config("cannot create \(url.path)")
            }
            if rclone.config.password != nil {
                let out = try rclone.run(["config", "encryption", "set"], json: false, timeout: 60)
                guard out.exitCode == 0, (try? String(contentsOf: url, encoding: .utf8))?.hasPrefix("# Encrypted rclone configuration") == true else {
                    try? fm.removeItem(at: url)
                    throw CloudError.config("the accounts file could not be encrypted: \(out.failureSummary)")
                }
            }
            return
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let out = try rclone.run(["listremotes"], json: false, timeout: 60)
        if out.exitCode != 0 {
            let text = out.log.map(\.message).joined(separator: " ")
            if text.contains("decrypt") || text.contains("password") {
                throw CloudError.config("\(url.path) does not open with the password AlphaReplica keeps in the keychain. It was left as it is; move it aside to start again, or restore the keychain item “rclone-config”.")
            }
            throw CloudError.config(out.failureSummary)
        }
    }

    public func remotes() throws -> [CloudRemote] {
        let out = try rclone.run(["listremotes", "--long", "--json"], timeout: 60)
        guard out.exitCode == 0 else { throw CloudError.config(out.failureSummary) }
        guard let list = try? JSONSerialization.jsonObject(with: out.stdout) as? [[String: Any]] else { return [] }
        return list.compactMap { o in
            guard let n = o["name"] as? String, !n.isEmpty else { return nil }
            return CloudRemote(name: n, type: o["type"] as? String ?? "", description: o["description"] as? String ?? "")
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Every backend rclone has, with its settings (for "Other service…").
    public func backends() throws -> [RcloneBackend] {
        let out = try rclone.run(["config", "providers"], json: false, timeout: 60)
        guard out.exitCode == 0, let list = try? JSONSerialization.jsonObject(with: out.stdout) as? [[String: Any]] else {
            throw CloudError.config(out.failureSummary)
        }
        let hidden: Set<String> = ["alias", "cache", "chunker", "combine", "compress", "crypt", "hasher", "union", "local", "memory",
                                   "tardigrade", "archive", "doi", "http"]
        return list.compactMap { o in
            guard let n = o["Name"] as? String, !hidden.contains(n), (o["Hide"] as? Bool) != true else { return nil }
            return RcloneBackend(name: n, description: o["Description"] as? String ?? n,
                                 options: (o["Options"] as? [[String: Any]] ?? []).map(RcloneOption.init(json:)))
        }.sorted { $0.description.localizedStandardCompare($1.description) == .orderedAscending }
    }

    /// Create remote `name` of backend `type` with `parameters`. Returns the first question rclone
    /// still has (sign in with the browser, a two-factor code…), or nil when the remote is ready.
    /// Passwords given here are stored obscured in the (encrypted) config.
    public func create(name: String, type: String, parameters: [String: String], cancel: CancelToken? = nil) throws -> RemoteQuestion? {
        guard CloudTarget.isValidRemoteName(name) else { throw CloudError.config("“\(name)” is not a valid name (\(CloudTarget.remoteNameRule))") }
        if try remotes().contains(where: { $0.name == name }) { throw CloudError.config("an account named “\(name)” already exists") }
        let pairs = parameters.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        do {
            return try step(name: name, ["config", "create", name, type] + pairs + ["--non-interactive", "--obscure"], cancel: cancel)
        } catch {
            // rclone writes the remote before it signs in: a refused sign-in leaves half an account. The name
            // was free before this call, so what is there now is that half: removed.
            if (try? remotes().contains(where: { $0.name == name })) == true { try? delete(name) }
            throw error
        }
    }

    /// Answer `question`; returns the next one, or nil when the remote is ready. A browser sign-in
    /// waits (up to `timeout`) until the operator finished it in the browser.
    public func answer(_ question: RemoteQuestion, with result: String, cancel: CancelToken? = nil, timeout: TimeInterval = 600) throws -> RemoteQuestion? {
        try step(name: question.remote, ["config", "update", question.remote, "--continue", "--state", question.state, "--result", result,
                                         "--non-interactive", "--obscure"], cancel: cancel, timeout: timeout)
    }

    private func step(name: String, _ args: [String], cancel: CancelToken?, timeout: TimeInterval = 120) throws -> RemoteQuestion? {
        let out = try rclone.run(args, json: false, cancel: cancel, timeout: timeout)
        guard out.exitCode == 0 else { throw CloudError.config(Self.cleanError(out)) }
        guard let o = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any] else {
            throw CloudError.config("rclone gave an answer AlphaReplica could not read")
        }
        let state = o["State"] as? String ?? ""
        let error = o["Error"] as? String ?? ""
        guard !state.isEmpty, let opt = o["Option"] as? [String: Any] else {
            if !error.isEmpty { throw CloudError.config(error) }
            return nil
        }
        return RemoteQuestion(remote: name, state: state, option: RcloneOption(json: opt), error: error)
    }

    /// rclone's "Error: …" line without the usage text it prints after it.
    static func cleanError(_ out: Rclone.Output) -> String {
        let lines = out.log.map(\.message)
        if let e = lines.first(where: { $0.hasPrefix("Error: ") }) { return String(e.dropFirst("Error: ".count)) }
        if let f = lines.first(where: { $0.contains("Fatal error: ") }), let r = f.range(of: "Fatal error: ") { return String(f[r.upperBound...]) }
        return out.failureSummary
    }

    /// Remove an account (also used when the operator abandons a setup half-way: rclone has already
    /// written the remote's first lines).
    public func delete(_ name: String) throws {
        guard CloudTarget.isValidRemoteName(name) else { return }
        let out = try rclone.run(["config", "delete", name], json: false, timeout: 60)
        guard out.exitCode == 0 else { throw CloudError.config(out.failureSummary) }
    }

    /// Reach `target` and list its top level: proves the account works and the folder can be read.
    /// Returns how many entries are there (0 for a folder that does not exist yet).
    public func check(_ target: CloudTarget, timeout: TimeInterval = 60) throws -> Int {
        if let p = target.problem { throw CloudError.invalidTarget(p) }
        let out = try rclone.run(["lsjson", target.rcloneSpec, "--max-depth", "1", "--no-mimetype", "--no-modtime"], timeout: timeout)
        if out.exitCode == 3 { return 0 }                                   // folder not created yet
        guard out.exitCode == 0 else { throw CloudError.remote(out.failureSummary) }
        return ((try? JSONSerialization.jsonObject(with: out.stdout)) as? [Any])?.count ?? 0
    }

    /// The folders directly inside `target`, sorted: what a browser shows (an S3 account's top lists its
    /// buckets). An empty list for a folder that does not exist yet.
    public func folders(in target: CloudTarget, timeout: TimeInterval = 60) throws -> [String] {
        if let p = target.problem { throw CloudError.invalidTarget(p) }
        let out = try rclone.run(["lsjson", target.rcloneSpec, "--dirs-only", "--max-depth", "1", "--no-mimetype", "--no-modtime"],
                                 timeout: timeout)
        if out.exitCode == 3 { return [] }                                   // folder not created yet
        guard out.exitCode == 0 else { throw CloudError.remote(out.failureSummary) }
        let list = (try? JSONSerialization.jsonObject(with: out.stdout)) as? [[String: Any]] ?? []
        return list.compactMap { o in (o["IsDir"] as? Bool) == true ? o["Name"] as? String : nil }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Space on the account, when the service reports it (`rclone about`).
    public func space(_ remote: String, timeout: TimeInterval = 30) -> (used: UInt64?, total: UInt64?, free: UInt64?)? {
        guard CloudTarget.isValidRemoteName(remote),
              let out = try? rclone.run(["about", remote + ":", "--json"], timeout: timeout), out.exitCode == 0,
              let o = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any] else { return nil }
        func n(_ k: String) -> UInt64? { (o[k] as? NSNumber).map { UInt64(max($0.int64Value, 0)) } }
        return (n("used"), n("total"), n("free"))
    }
}
