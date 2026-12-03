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
        // OneDrive / SharePoint
        "config_type": ("What should this account reach?", "Your own OneDrive (personal, work or school), or a SharePoint site."),
        "config_driveid": ("Which drive?", ""),
        "config_drive_ok": ("Is this the right drive?", ""),
        "config_site_url": ("Which SharePoint site?", "Its name, or its address as the browser shows it."),
        "config_search_term": ("Search for a SharePoint site", "Type part of the site's name."),
        "config_site": ("Which site?", ""),
        "config_driveid_fixed": ("Drive ID", ""),
        "config_siteid": ("Site ID", ""),
        "config_sharepoint_url": ("Site path on the server", "For example /teams/hr."),
        // iCloud
        "config_2fa": ("Two-factor code", "A code was sent to your trusted devices: type it. Or type sms to get it by text message."),
        "config_2fa_phone": ("Which phone gets the text message?", ""),
        "config_2fa_sms": ("Code from the text message", ""),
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
        guard out.exitCode == 0 else {
            let raw = Self.cleanError(out)
            throw CloudError.config(RcloneErrorText.plain(raw, backend: args.count > 3 && args[1] == "create" ? args[3] : "").map { "\($0)\n\(raw)" } ?? raw)
        }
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

    // MARK: Checking

    /// Every check, browse and listing call gives up fast instead of retrying for minutes: a wrong
    /// address or key answers in seconds with rclone's real error (uploads keep rclone's retries).
    public static let fastFail = ["--retries", "1", "--low-level-retries", "1", "--contimeout", "10s", "--timeout", "30s"]
    /// Past this, a check is stopped (what rclone said until then is kept).
    public static let checkTimeout: TimeInterval = 45

    private func list(_ spec: String, _ extra: [String] = [], cancel: CancelToken? = nil, timeout: TimeInterval) throws -> Rclone.Output {
        try rclone.run(["lsjson", spec, "--max-depth", "1", "--no-mimetype", "--no-modtime"] + extra + Self.fastFail, cancel: cancel, timeout: timeout)
    }

    /// The backend of remote `name` ("s3", "webdav"…), or "" (a local folder, or not found).
    func backend(of name: String) -> String {
        guard !name.isEmpty else { return "local" }
        return (try? remotes().first { $0.name == name }?.type) ?? ""
    }

    /// Reach `target` and list its top level: proves the account works and the folder can be read.
    /// Returns how many entries are there (0 for a folder that does not exist yet). An account's top
    /// that is not there is a wrong address, never "empty"; on a bucket service, a folder whose bucket
    /// does not exist is said so (AlphaReplica never creates buckets).
    public func check(_ target: CloudTarget, timeout: TimeInterval = CloudAccounts.checkTimeout) throws -> Int {
        if let p = target.problem { throw CloudError.invalidTarget(p) }
        let out = try list(target.rcloneSpec, timeout: timeout)
        if out.exitCode == 3 && !out.timedOut {
            try notFound(target, timeout: timeout)
            return 0                                                       // folder not created yet
        }
        guard out.exitCode == 0 else { throw CloudError.unreachable(out.explanation(backend: backend(of: target.remote))) }
        return ((try? JSONSerialization.jsonObject(with: out.stdout)) as? [Any])?.count ?? 0
    }

    /// `target` does not exist (rclone's exit 3): fine for a folder the first copy will make; not for
    /// the account's top, nor for a bucket.
    private func notFound(_ target: CloudTarget, timeout: TimeInterval) throws {
        guard !target.remote.isEmpty else { return }
        let parts = target.path.split(separator: "/")
        if parts.isEmpty { throw CloudError.unreachable(RcloneErrorText.badAddress) }
        let type = backend(of: target.remote)
        guard ["s3", "b2", "azureblob"].contains(type) else { return }
        let bucket = String(parts[0])
        let out = parts.count == 1 ? nil : try list(CloudTarget(remote: target.remote, path: bucket).rcloneSpec, timeout: timeout)
        if out == nil || out?.exitCode == 3 {
            throw CloudError.unreachable("There is no \(type == "azureblob" ? "container" : "bucket") “\(bucket)” on this account (or the key cannot see it). AlphaReplica never creates one: create it in the service's console, or check the name.")
        }
    }

    /// The folders directly inside `target`, sorted: what a browser shows (an S3 account's top lists its
    /// buckets). An empty list for a folder that does not exist yet; an account's top that is not there
    /// is an error (a wrong address).
    public func folders(in target: CloudTarget, timeout: TimeInterval = CloudAccounts.checkTimeout) throws -> [String] {
        if let p = target.problem { throw CloudError.invalidTarget(p) }
        let out = try rclone.run(["lsjson", target.rcloneSpec, "--dirs-only", "--max-depth", "1", "--no-mimetype", "--no-modtime"] + Self.fastFail,
                                 timeout: timeout)
        if out.exitCode == 3 && !out.timedOut {
            try notFound(target, timeout: timeout)
            return []                                                      // folder not created yet
        }
        guard out.exitCode == 0 else { throw CloudError.unreachable(out.explanation(backend: backend(of: target.remote))) }
        let list = (try? JSONSerialization.jsonObject(with: out.stdout)) as? [[String: Any]] ?? []
        return list.compactMap { o in (o["IsDir"] as? Bool) == true ? o["Name"] as? String : nil }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Test a new account once, right after it was made: list its top (and the bucket, when one was
    /// given). Never retried by itself (a server may lock an account after repeated refusals). On an
    /// SFTP server, `pinHostKey` records the server's key on this first connection (trust on first use)
    /// and returns its fingerprint for the operator to compare.
    public func checkAccount(_ name: String, type: String, bucket: String = "", pinHostKey: Bool = false, cancel: CancelToken? = nil,
                             timeout: TimeInterval = CloudAccounts.checkTimeout) throws -> AccountCheck {
        guard CloudTarget.isValidRemoteName(name) else { throw CloudError.config("“\(name)” is not a valid name (\(CloudTarget.remoteNameRule))") }
        let usesBuckets = ["s3", "b2", "azureblob"].contains(type)
        let word = type == "azureblob" ? "container" : "bucket"
        let pin = pinHostKey && type == "sftp" ? ["--sftp-pin-host-key"] : []
        let top = try list(name + ":", pin, cancel: cancel, timeout: timeout)
        let hostKey = Self.pinnedHostKey(top.log)
        func fail(_ out: Rclone.Output) -> AccountCheck {
            AccountCheck(verdict: .fails, message: out.explanation(backend: type), detail: out.firstError ?? "", hostKey: hostKey)
        }
        func inBucket() throws -> AccountCheck? {
            guard usesBuckets, !bucket.isEmpty else { return nil }
            let out = try list("\(name):\(bucket)", cancel: cancel, timeout: timeout)
            if out.exitCode == 0 { return nil }
            if out.exitCode == 3 && !out.timedOut {
                return AccountCheck(verdict: .fails, message: "No \(word) “\(bucket)” for this account (check the name and the region), or the key cannot see it. AlphaReplica never creates one.",
                                    detail: out.firstError ?? "")
            }
            return fail(out)
        }
        switch top.exitCode {
        case 0:
            if let bad = try inBucket() { return bad }
            let entries = (try? JSONSerialization.jsonObject(with: top.stdout)) as? [[String: Any]] ?? []
            let dirs = entries.filter { ($0["IsDir"] as? Bool) == true }.count
            let message: String
            if usesBuckets && !bucket.isEmpty {
                message = "Works: \(word) “\(bucket)” found."
            } else if usesBuckets {
                message = dirs == 0 ? "Works, but there is no \(word) yet. AlphaReplica never creates one: create it in the service's console."
                                    : "Works: \(dirs) \(word)\(dirs == 1 ? "" : "s") found."
            } else {
                message = entries.isEmpty ? "Works: the top folder is empty." : "Works: \(entries.count) item\(entries.count == 1 ? "" : "s") at the top."
            }
            return AccountCheck(verdict: .works, message: message, detail: "", hostKey: hostKey)
        case 3 where !top.timedOut:
            return AccountCheck(verdict: .fails, message: RcloneErrorText.badAddress, detail: top.firstError ?? "", hostKey: hostKey)
        default:
            // A key limited to some buckets cannot list them all: the bucket it may use tells.
            if usesBuckets, !bucket.isEmpty, !top.timedOut, Self.isRefusal(top.firstError ?? "", type: type) {
                if let bad = try inBucket() { return bad }
                return AccountCheck(verdict: .worksInBucketOnly,
                                    message: "Works with \(word) “\(bucket)”. The key cannot list your other \(word)s: that is fine, the destination's folder starts with “\(bucket)/”.",
                                    detail: top.firstError ?? "", hostKey: hostKey)
            }
            return fail(top)
        }
    }

    /// An authorisation refusal (the key is known but may not do this), as opposed to a wrong key or address.
    static func isRefusal(_ e: String, type: String) -> Bool {
        if e.contains("InvalidAccessKeyId") || e.contains("SignatureDoesNotMatch") || e.contains("AuthenticationFailed") || e.contains("bad_auth_token") { return false }
        return e.contains("AccessDenied") || e.contains("StatusCode: 403") || e.contains("AuthorizationFailure")
            || e.contains("AuthorizationPermissionMismatch") || e.contains("not authorized") || (type == "b2" && e.lowercased().contains("unauthorized"))
    }

    /// "ecdsa-sha2-nistp256 SHA256:…" from rclone's "Pinned … host key SHA256:… for HOST in config".
    static func pinnedHostKey(_ log: [RcloneLogLine]) -> String? {
        for l in log where l.message.hasPrefix("Pinned ") && l.message.contains(" host key ") {
            let w = l.message.split(separator: " ")
            guard w.count > 4, w[2] == "host", w[3] == "key" else { continue }
            return "\(w[1]) \(w[4])"
        }
        return nil
    }

    /// Write a small file in `folder` of account `name` (an S3 account: in a bucket), read it back,
    /// compare, and remove it: what every copy needs (write, then read for the verification).
    public func testWrite(_ name: String, type: String, folder: String, cancel: CancelToken? = nil,
                          timeout: TimeInterval = CloudAccounts.checkTimeout) throws -> AccountCheck {
        let file = "alphareplica-test-\(UUID().uuidString.prefix(8).lowercased()).txt"
        let target = CloudTarget(remote: name, path: folder).appending(file)
        if let p = target.problem { throw CloudError.invalidTarget(p) }
        let payload = Data("AlphaReplica write test \(UUID().uuidString)\n".utf8)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("alphareplica-\(UUID().uuidString)-\(file)")
        try payload.write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        let put = try rclone.run(["copyto", local.path, target.rcloneSpec] + Self.fastFail, cancel: cancel, timeout: timeout)
        guard put.exitCode == 0 else {
            return AccountCheck(verdict: .fails, message: "AlphaReplica could not write a file there. " + put.explanation(backend: type), detail: put.firstError ?? "")
        }
        let back = try rclone.run(["cat", target.rcloneSpec] + Self.fastFail, cancel: cancel, timeout: timeout)
        var check: AccountCheck
        if back.exitCode != 0 {
            check = AccountCheck(verdict: .fails, message: "It can write but cannot read back: read-back verification would fail. Give the key read permission, or choose the provider checksum. " + back.explanation(backend: type),
                                 detail: back.firstError ?? "")
        } else if back.stdout != payload {
            check = AccountCheck(verdict: .fails, message: "The file read back differs from the one written.", detail: "")
        } else {
            check = AccountCheck(verdict: .works, message: "Writing and reading back work.", detail: "")
        }
        let del = try rclone.run(["deletefile", target.rcloneSpec] + Self.fastFail, cancel: cancel, timeout: timeout)
        if del.exitCode != 0 { check.message += " The test file “\(target.path)” stays there (harmless)." }
        return check
    }

    /// Space on the account, when the service reports it (`rclone about`).
    public func space(_ remote: String, timeout: TimeInterval = 30) -> (used: UInt64?, total: UInt64?, free: UInt64?)? {
        guard CloudTarget.isValidRemoteName(remote),
              let out = try? rclone.run(["about", remote + ":", "--json"] + Self.fastFail, timeout: timeout), out.exitCode == 0,
              let o = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any] else { return nil }
        func n(_ k: String) -> UInt64? { (o[k] as? NSNumber).map { UInt64(max($0.int64Value, 0)) } }
        return (n("used"), n("total"), n("free"))
    }
}

/// What testing a new account found, in plain words.
public struct AccountCheck: Sendable, Equatable {
    public enum Verdict: Sendable, Equatable {
        case works
        /// The key cannot list the account's buckets but can use the one given (a bucket-limited key).
        case worksInBucketOnly
        case fails
    }
    public var verdict: Verdict
    /// What was found, or what is wrong.
    public var message: String
    /// rclone's own words for a failure (empty when it works).
    public var detail: String
    /// SFTP: the server's key pinned on this first connection ("ssh-ed25519 SHA256:…").
    public var hostKey: String?

    public init(verdict: Verdict, message: String, detail: String = "", hostKey: String? = nil) {
        self.verdict = verdict; self.message = message; self.detail = detail; self.hostKey = hostKey
    }

    public var works: Bool { verdict != .fails }
}
