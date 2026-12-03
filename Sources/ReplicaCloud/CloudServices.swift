import Foundation

/// The services AlphaReplica offers by name when adding a cloud account, each a ready-made rclone
/// backend with the few settings it needs. Anything else rclone supports is under "Other service…"
/// (a form built from `rclone config providers`). Every key handed to rclone exists for its backend in
/// rclone 1.76 (a test checks it: rclone takes an unknown key silently and does nothing with it).
public struct CloudService: Sendable, Identifiable, Equatable {
    public struct Field: Sendable, Equatable, Identifiable {
        public enum Kind: Sendable, Equatable { case text, secret, toggle, choice([Choice]) }

        /// One entry of a choice: what the operator reads, and the rclone settings it gives (a region's
        /// endpoint, FTPS…).
        public struct Choice: Sendable, Equatable, Hashable, Identifiable {
            public var value: String
            public var label: String
            public var sets: [String: String]
            public var id: String { value }
            public init(_ value: String, _ label: String, sets: [String: String] = [:]) {
                self.value = value; self.label = label; self.sets = sets
            }
        }

        /// The field is shown, required and handed over only while the choice `key` is one of `values`.
        public struct Condition: Sendable, Equatable {
            public var key: String
            public var values: [String]
        }

        public var key: String
        public var label: String
        public var placeholder: String
        public var kind: Kind
        public var optional: Bool
        public var help: String
        /// A setting AlphaReplica acts on itself (it builds rclone settings from it); never handed to
        /// rclone as it is.
        public var local: Bool
        public var shownWhen: Condition?
        public var id: String { key }

        public init(_ key: String, _ label: String, _ placeholder: String = "", kind: Kind = .text, optional: Bool = false, help: String = "",
                    local: Bool = false, shownWhen: (String, [String])? = nil) {
            self.key = key; self.label = label; self.placeholder = placeholder; self.kind = kind; self.optional = optional; self.help = help
            self.local = local
            self.shownWhen = shownWhen.map { Condition(key: $0.0, values: $0.1) }
        }

        public var choices: [Choice] {
            if case .choice(let c) = kind { return c }
            return []
        }
    }

    public var id: String
    public var title: String
    /// rclone backend.
    public var type: String
    /// Settings that make the backend this service (provider=Wasabi, vendor=nextcloud…).
    public var fixed: [String: String]
    public var fields: [Field]
    /// Signs in through the browser (OAuth): rclone opens it and waits.
    public var browserSignIn: Bool
    /// What the folder looks like on this service.
    public var pathHint: String
    /// What to know before relying on it (limits, costs, account settings).
    public var note: String
    /// The checksum the service keeps, for the "provider checksum" choice; empty: none (read-back only).
    public var providerHash: String

    /// The value of the "Other…" entry of a choice: the text fields under it are used instead.
    public static let otherChoice = "*other"
    /// The optional bucket (container) of bucket services: tested right after the account is made,
    /// and offered as the destination's folder. AlphaReplica's own; never handed to rclone.
    public static let bucketKey = "bucket"

    /// Folders live in buckets (containers) here: the account's top lists them.
    public var usesBuckets: Bool { ["s3", "b2", "azureblob"].contains(type) }
    /// The optional "write a small file and read it back" test makes sense here (iCloud is slow and
    /// Proton signs in again; both are left out).
    public var canTestWrite: Bool { !["iclouddrive", "protondrive"].contains(type) }

    // MARK: Values

    /// What a field holds: a choice's selected value (its first entry when none was picked), or the
    /// typed text, cleaned (spaces and line breaks around it; for a secret, line breaks only).
    public func value(_ key: String, in values: [String: String]) -> String {
        guard let f = fields.first(where: { $0.key == key }) else { return (values[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        return value(f, values)
    }

    func value(_ f: Field, _ values: [String: String]) -> String {
        switch f.kind {
        case .choice(let cs):
            if let v = values[f.key], cs.contains(where: { $0.value == v }) { return v }
            return cs.first?.value ?? ""
        case .secret: return (values[f.key] ?? "").trimmingCharacters(in: .newlines)
        case .text, .toggle: return (values[f.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The fields to show for these values (an endpoint under a region's "Other…", the SAS link in SAS mode…).
    public func visibleFields(_ values: [String: String]) -> [Field] {
        fields.filter { f in
            guard let c = f.shownWhen else { return true }
            return c.values.contains(value(c.key, in: values))
        }
    }

    /// The bucket the operator gave, or "".
    public func bucket(_ values: [String: String]) -> String {
        visibleFields(values).contains { $0.key == Self.bucketKey } ? value(Self.bucketKey, in: values) : ""
    }

    /// Settings handed to `rclone config create`. For Google Drive, the "Folder or shared drive" field
    /// (an address copied from the browser, or an ID) becomes `root_folder_id` or `team_drive`; a
    /// choice adds the settings it stands for; a Nextcloud or WebDAV address gets what rclone needs.
    public func parameters(_ values: [String: String]) -> [String: String] {
        var p = fixed
        for f in visibleFields(values) {
            let v = value(f, values)
            if case .choice(let cs) = f.kind {
                if let c = cs.first(where: { $0.value == v }) { for (k, x) in c.sets { p[k] = x } }
                if !f.local && !v.isEmpty && v != Self.otherChoice { p[f.key] = v }
                continue
            }
            if !f.local && !v.isEmpty { p[f.key] = v }
        }
        if fixed["vendor"] == "nextcloud", let url = p["url"], let dav = Self.nextcloudDAV(url, user: p["user"] ?? "") {
            p["url"] = dav
        } else if type == "webdav", let url = p["url"] {
            p["url"] = Self.withScheme(url)
        }
        if type == "drive", let raw = p.removeValue(forKey: Self.driveLocationKey) {
            switch GoogleDriveLocation.parse(raw) {
            case .folder(let id)?: p["root_folder_id"] = id
            case .sharedDrive(let id)?: p["team_drive"] = id
            case .myDrive?, nil: break                                    // nil: refused by problem() first
            }
        }
        if id == "r2", let endpoint = Self.r2Endpoint(value(Self.r2AccountKey, in: values), jurisdiction: value(Self.r2JurisdictionKey, in: values)) {
            p["endpoint"] = endpoint
        }
        if let otp = p["otp_secret_key"] {                                 // Base32, as authenticator apps show it
            p["otp_secret_key"] = otp.uppercased().filter { !$0.isWhitespace }
        }
        return p
    }

    /// The required fields still empty (a choice still on "Choose…" counts).
    public func missing(_ values: [String: String]) -> [Field] {
        visibleFields(values).filter { f in
            guard !f.optional else { return false }
            switch f.kind {
            case .toggle: return false
            case .choice: return value(f, values).isEmpty
            case .text, .secret: return value(f, values).trimmingCharacters(in: .whitespaces).isEmpty
            }
        }
    }

    // MARK: Checks before rclone

    /// What is wrong with filled-in fields (beyond missing ones), or nil. Create waits until it is fixed.
    public func problem(_ values: [String: String], flags: [String: Bool]) -> String? {
        let shown = Set(visibleFields(values).map(\.key))
        func v(_ k: String) -> String { shown.contains(k) ? value(k, in: values) : "" }

        let bucket = v(Self.bucketKey)
        if bucket.contains("/") || bucket.contains(where: \.isWhitespace) {
            return "\(id == "azure" ? "Container" : "Bucket"): only its name (the folder comes with the destination)."
        }
        if type == "s3" {
            let key = v("access_key_id")
            if key.contains(where: \.isWhitespace) { return "Access key ID: no spaces." }
            if id == "aws", key.hasPrefix("ASIA"), v("session_token").isEmpty {
                return "This is a temporary key (it starts with ASIA): it also needs its session token."
            }
            if id != "s3other", let e = Self.endpointProblem(v("endpoint")) { return e }
            if !v("region").isEmpty, v("region").range(of: "^[a-z0-9-]+$", options: .regularExpression) == nil {
                return "Region: a code such as \(fields.first { $0.key == "region" }?.placeholder.nonEmpty ?? "fr-par") (lowercase, no spaces)."
            }
            if id == "s3other", !v("endpoint").isEmpty, Self.httpURL(v("endpoint")) == nil {
                return "Endpoint: the server's address, such as https://s3.example.com or http://192.168.1.10:9000."
            }
        }
        if id == "r2" {
            let raw = v(Self.r2AccountKey)
            if raw.contains("r2.dev") { return "That is a public bucket address (r2.dev): give the Account ID, or the S3 API address." }
            if !raw.isEmpty {
                guard let given = Self.r2Parse(raw) else {
                    return "Account ID: the 32-character ID from Cloudflare › R2, or the S3 API address (https://….r2.cloudflarestorage.com)."
                }
                let picked = v(Self.r2JurisdictionKey)
                if let j = given.jurisdiction, !picked.isEmpty, j != picked {
                    return "The address is for the “\(j)” jurisdiction, not “\(picked)”: choose one."
                }
            }
        }
        if type == "webdav", fixed["vendor"] != "nextcloud" {
            let url = v("url")
            if !url.isEmpty, Self.httpURL(Self.withScheme(url)) == nil {
                return "Address: the server's WebDAV address, such as https://dav.example.com/."
            }
        }
        if fixed["vendor"] == "nextcloud" {
            let url = v("url"), user = v("user")
            if let path = URLComponents(string: Self.withScheme(url))?.path, path.hasPrefix("/s/") || path.contains("/index.php/s/") {
                return "That is a share link. Give the server's address (https://cloud.example.com), or the WebDAV address from Files › Settings."
            }
            if !url.isEmpty, !user.isEmpty, Self.nextcloudDAV(url, user: user) == nil {
                return "Nextcloud address: the server's address (https://cloud.example.com), or the WebDAV address its Files settings show."
            }
            return nil
        }
        if type == "sftp" || type == "ftp" {
            let host = v("host")
            if !host.isEmpty, host.contains("://") || host.contains("@") || host.contains("/") || host.contains(where: \.isWhitespace) {
                return "Host: the server's name or address only (no \(type)://, no user@, no folder)."
            }
            if host.filter({ $0 == ":" }).count == 1 { return "Host: give the port in the Port field." }
            let port = v("port")
            if !port.isEmpty, !(Int(port).map { (1...65535).contains($0) } ?? false) { return "Port: a number from 1 to 65535." }
        }
        if type == "sftp" {
            let key = v("key_file")
            if key.isEmpty && v("pass").isEmpty { return "Give a password or a private key file." }
            if key.hasSuffix(".pub") { return "Private key file: the private key, not the .pub file next to it." }
        }
        if type == "protondrive" {
            let code = v("2fa")
            if !code.isEmpty, code.count != 6 || !code.allSatisfy(\.isASCII) || !code.allSatisfy(\.isNumber) {
                return "Two-factor code: the 6 digits your authenticator shows now."
            }
            let secret = v("otp_secret_key").uppercased().filter { !$0.isWhitespace }
            if !secret.isEmpty, !secret.allSatisfy({ "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".contains($0) }) {
                return "Two-factor secret: the letters and digits (2 to 7) shown as text when you set up the authenticator."
            }
        }
        if type == "azureblob" {
            let account = v("account")
            if account.contains(".") || account.contains("/") || account.contains(where: \.isWhitespace) {
                return "Storage account: just its name, not its address."
            }
            let sas = v("sas_url")
            if !sas.isEmpty, !sas.hasPrefix("https://") || !sas.contains("?") {
                return "SAS link: paste the whole link (https://…?…), as Azure shows it."
            }
        }
        guard type == "drive" else { return nil }
        let raw = (values[Self.driveLocationKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        guard let location = GoogleDriveLocation.parse(raw) else {
            return "Folder or shared drive: paste the folder's address (drive.google.com/drive/folders/…) or its ID."
        }
        if flags[Self.pickSharedDriveKey] == true, location != .myDrive {
            return "Give a folder or a shared drive, or choose a shared drive after signing in — not both."
        }
        return nil
    }

    /// Something worth knowing about these values that does not stop Create (an unencrypted address,
    /// an ID that looks like the wrong one), or nil.
    public func advice(_ values: [String: String]) -> String? {
        let shown = Set(visibleFields(values).map(\.key))
        func v(_ k: String) -> String { shown.contains(k) ? value(k, in: values) : "" }
        for k in ["url", "endpoint"] where v(k).lowercased().hasPrefix("http://") {
            return "http:// is not encrypted: the password and the files cross the network in clear. Use https:// unless the server is on your own network."
        }
        if type == "ftp", v("ftp_security") == "plain" {
            return "Plain FTP sends the password in clear: choose FTPS if the server offers it."
        }
        if type == "b2", v("account").range(of: "^[0-9a-f]{12}$", options: .regularExpression) != nil {
            return "This looks like your account ID. Unless you paste the master key, create an application key (Backblaze › Application Keys) and use its key ID."
        }
        return nil
    }

    /// The answer AlphaReplica gives itself to a question rclone asks while setting this service up
    /// (the operator already chose in the form), or nil when the operator must answer.
    public func automaticAnswer(to question: RemoteQuestion, flags: [String: Bool]) -> String? {
        if question.isBrowserSignIn { return "true" }
        // "Configure this as a Shared Drive?" / "Change current Shared Drive …?": settled by the form.
        if type == "drive", question.option.name == "config_change_team_drive" {
            return flags[Self.pickSharedDriveKey] == true ? "true" : "false"
        }
        return nil
    }

    // MARK: Addresses

    /// "https://" added to an address typed without its scheme (rclone reads "host:port/" as a bad URL).
    static func withScheme(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t.contains("://") ? t : "https://" + t
    }

    /// An http(s) address with a host, or nil.
    static func httpURL(_ s: String) -> URLComponents? {
        guard !s.contains(where: \.isWhitespace), let c = URLComponents(string: Self.withScheme(s)),
              let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http", let h = c.host, !h.isEmpty else { return nil }
        return c
    }

    /// A cloud service's endpoint: a host name, optionally with https://, nothing else.
    static func endpointProblem(_ s: String) -> String? {
        guard !s.isEmpty else { return nil }
        if s.lowercased().hasPrefix("http://") { return "Endpoint: this service needs https://." }
        guard let c = httpURL(s), c.path.isEmpty || c.path == "/", c.query == nil, c.port == nil else {
            return "Endpoint: the host name only, such as s3.eu-central-2.wasabisys.com (no bucket, no folder)."
        }
        return nil
    }

    /// Nextcloud's WebDAV address as rclone needs it, …/remote.php/dav/files/USER/ (rclone refuses the
    /// old …/remote.php/webdav/ that Nextcloud still shows). Takes that address, the old one, the
    /// server's own address, or a page of its web interface, and completes it. Nil when it is not an
    /// http(s) address or the user is missing.
    public static func nextcloudDAV(_ address: String, user: String) -> String? {
        var t = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://") { t = "https://" + t }
        guard var c = URLComponents(string: t), let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = c.host, !host.isEmpty else { return nil }
        let login = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = login.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? login
        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if let r = path.range(of: "/remote.php/") ?? (path.hasSuffix("/remote.php") ? path.range(of: "/remote.php", options: .backwards) : nil) {
            let base = String(path[..<r.lowerBound])
            let rest = String(path[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if rest.hasPrefix("dav/files/") {
                // already the right form
            } else if rest == "webdav" || rest.hasPrefix("webdav/") {
                guard !id.isEmpty else { return nil }
                path = base + "/remote.php/dav/files/" + id + String(rest.dropFirst("webdav".count))
            } else if rest.isEmpty || rest == "dav" {
                guard !id.isEmpty else { return nil }
                path = base + "/remote.php/dav/files/" + id
            } else {
                return nil
            }
        } else {
            // The server's address, or a page of its web interface (…/index.php/apps/files/…).
            if let r = path.range(of: "/index.php") { path = String(path[..<r.lowerBound]) }
            if path.hasSuffix("/apps/files") { path.removeLast("/apps/files".count) }
            guard !id.isEmpty else { return nil }
            path += "/remote.php/dav/files/" + id
        }
        c.percentEncodedPath = path + "/"
        c.query = nil
        c.fragment = nil
        return c.string
    }

    /// Cloudflare R2's S3 address: https://ACCOUNT.r2.cloudflarestorage.com, or
    /// https://ACCOUNT.JURISDICTION.r2.cloudflarestorage.com for a bucket made in a jurisdiction (eu,
    /// fedramp, us: developers.cloudflare.com/r2/reference/data-location). Takes the Account ID or that
    /// address pasted whole. Nil when it is neither.
    public static func r2Endpoint(_ given: String, jurisdiction: String) -> String? {
        guard let p = r2Parse(given) else { return nil }
        let j = jurisdiction.isEmpty ? (p.jurisdiction ?? "") : jurisdiction
        return "https://\(p.account)\(j.isEmpty ? "" : "." + j).r2.cloudflarestorage.com"
    }

    static func r2Parse(_ given: String) -> (account: String, jurisdiction: String?)? {
        let t = given.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let alnum = { (s: Substring) in !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }
        if !t.contains(".") && !t.contains("/") { return alnum(Substring(t)) ? (t, nil) : nil }
        guard let c = URLComponents(string: withScheme(t)), c.scheme == "https", let host = c.host,
              host.hasSuffix(".r2.cloudflarestorage.com"), c.path.isEmpty || c.path == "/" else { return nil }
        let labels = host.dropLast(".r2.cloudflarestorage.com".count).split(separator: ".")
        guard let account = labels.first, alnum(account) else { return nil }
        if labels.count == 1 { return (String(account), nil) }
        guard labels.count == 2, r2Jurisdictions.contains(String(labels[1])) else { return nil }
        return (String(account), String(labels[1]))
    }

    static let r2Jurisdictions = ["eu", "fedramp", "us"]

    // MARK: Services

    static let driveLocationKey = "root_folder_id"
    static let pickSharedDriveKey = "pick_shared_drive"
    static let r2AccountKey = "r2_account"
    static let r2JurisdictionKey = "r2_jurisdiction"

    static let keys = [Field("access_key_id", "Access key ID"), Field("secret_access_key", "Secret access key", kind: .secret)]

    static func bucketField(_ label: String = "Bucket") -> Field {
        Field(bucketKey, label, "to test now, and to copy into", optional: true,
              help: "AlphaReplica tests it right after Create and offers it as the destination's folder; a key limited to some \(label.lowercased())s needs it. It must exist: AlphaReplica never creates \(label.lowercased())s.",
              local: true)
    }

    /// A region picker whose entries set the region's endpoint (and region), with "Other…" for one
    /// that is not listed yet.
    static func regions(_ key: String, _ list: [(String, String, [String: String])]) -> Field {
        Field(key, "Region", kind: .choice([Field.Choice("", "Choose…")] + list.map { Field.Choice($0.0, $0.1, sets: $0.2) }
                                           + [Field.Choice(otherChoice, "Other…")]),
              help: "the region the bucket was created in (the provider's console shows it next to the bucket).", local: true)
    }

    /// Wasabi's service addresses: rclone 1.76's list (backend/s3/provider/Wasabi.yaml), plus US West 2
    /// and EU West 3 from docs.wasabi.com ("What are the service URLs for Wasabi's storage regions").
    static let wasabiEndpoints: [(host: String, label: String)] = [
        ("s3.wasabisys.com", "US East 1 (N. Virginia)"), ("s3.us-east-2.wasabisys.com", "US East 2 (N. Virginia)"),
        ("s3.us-central-1.wasabisys.com", "US Central 1 (Texas)"), ("s3.us-west-1.wasabisys.com", "US West 1 (Oregon)"),
        ("s3.us-west-2.wasabisys.com", "US West 2 (San Jose)"), ("s3.ca-central-1.wasabisys.com", "CA Central 1 (Toronto)"),
        ("s3.eu-central-1.wasabisys.com", "EU Central 1 (Amsterdam)"), ("s3.eu-central-2.wasabisys.com", "EU Central 2 (Frankfurt)"),
        ("s3.eu-west-1.wasabisys.com", "EU West 1 (London)"), ("s3.eu-west-2.wasabisys.com", "EU West 2 (Paris)"),
        ("s3.eu-west-3.wasabisys.com", "EU West 3 (United Kingdom)"), ("s3.eu-south-1.wasabisys.com", "EU South 1 (Milan)"),
        ("s3.ap-northeast-1.wasabisys.com", "AP Northeast 1 (Tokyo)"), ("s3.ap-northeast-2.wasabisys.com", "AP Northeast 2 (Osaka)"),
        ("s3.ap-southeast-1.wasabisys.com", "AP Southeast 1 (Singapore)"), ("s3.ap-southeast-2.wasabisys.com", "AP Southeast 2 (Sydney)"),
    ]

    /// Scaleway's regions and their endpoints (rclone 1.76, backend/s3/provider/Scaleway.yaml).
    static let scalewayRegions: [(region: String, endpoint: String, label: String)] = [
        ("fr-par", "s3.fr-par.scw.cloud", "Paris, France"), ("nl-ams", "s3.nl-ams.scw.cloud", "Amsterdam, The Netherlands"),
        ("pl-waw", "s3.pl-waw.scw.cloud", "Warsaw, Poland"), ("it-mil", "s3.it-mil.scw.cloud", "Milan, Italy"),
    ]

    /// OVHcloud's regions and their endpoints (rclone 1.76, backend/s3/provider/OVHcloud.yaml).
    static let ovhRegions: [(region: String, endpoint: String, label: String)] = [
        ("gra", "s3.gra.io.cloud.ovh.net", "Gravelines, France"), ("rbx", "s3.rbx.io.cloud.ovh.net", "Roubaix, France"),
        ("sbg", "s3.sbg.io.cloud.ovh.net", "Strasbourg, France"), ("eu-west-par", "s3.eu-west-par.io.cloud.ovh.net", "Paris, France (3AZ)"),
        ("de", "s3.de.io.cloud.ovh.net", "Frankfurt, Germany"), ("uk", "s3.uk.io.cloud.ovh.net", "London, United Kingdom"),
        ("waw", "s3.waw.io.cloud.ovh.net", "Warsaw, Poland"), ("bhs", "s3.bhs.io.cloud.ovh.net", "Beauharnois, Canada"),
        ("ca-east-tor", "s3.ca-east-tor.io.cloud.ovh.net", "Toronto, Canada"), ("sgp", "s3.sgp.io.cloud.ovh.net", "Singapore"),
        ("ap-southeast-syd", "s3.ap-southeast-syd.io.cloud.ovh.net", "Sydney, Australia"), ("ap-south-mum", "s3.ap-south-mum.io.cloud.ovh.net", "Mumbai, India"),
        ("us-east-va", "s3.us-east-va.io.cloud.ovh.us", "Vint Hill, Virginia, USA"), ("us-west-or", "s3.us-west-or.io.cloud.ovh.us", "Hillsboro, Oregon, USA"),
        ("rbx-archive", "s3.rbx-archive.io.cloud.ovh.net", "Roubaix, France (Cold Archive)"),
    ]

    static let s3Fixed = ["no_check_bucket": "true"]                // AlphaReplica never creates buckets

    public static let all: [CloudService] = [
        CloudService(id: "aws", title: "Amazon S3", type: "s3", fixed: s3Fixed.merging(["provider": "AWS"]) { $1 },
                     fields: [Field("access_key_id", "Access key ID", "AKIA…",
                                    help: "an IAM user's key (it starts with AKIA), not the root account's. It must list the bucket and read and write its files (s3:ListBucket, s3:GetObject, s3:PutObject); listing all your buckets also needs s3:ListAllMyBuckets."),
                              Field("secret_access_key", "Secret access key", kind: .secret),
                              Field("session_token", "Session token", kind: .secret, optional: true, help: "only for a temporary key (it starts with ASIA)."),
                              Field("region", "Region", "eu-west-3", help: "the one shown in the bucket's properties."),
                              bucketField()],
                     browserSignIn: false, pathHint: "bucket/folder",
                     note: "Read-back downloads every file again, and AWS bills that traffic: the provider checksum avoids it.",
                     providerHash: "md5"),
        CloudService(id: "wasabi", title: "Wasabi", type: "s3", fixed: s3Fixed.merging(["provider": "Wasabi"]) { $1 },
                     fields: keys + [regions("wasabi_region", wasabiEndpoints.map { ($0.host, $0.label, ["endpoint": $0.host]) }),
                                     Field("endpoint", "Endpoint", "s3.REGION.wasabisys.com", shownWhen: ("wasabi_region", [otherChoice])),
                                     bucketField()],
                     browserSignIn: false, pathHint: "bucket/folder",
                     note: "Keys: Wasabi console › Access Keys. Pick the bucket's own region: another one answers with a redirect error.",
                     providerHash: "md5"),
        CloudService(id: "r2", title: "Cloudflare R2", type: "s3",
                     fixed: s3Fixed.merging(["provider": "Cloudflare", "acl": "private", "region": "auto"]) { $1 },
                     fields: [Field("access_key_id", "Access key ID",
                                    help: "Cloudflare › R2 › API Tokens: create a token with “Object Read & Write” and copy its Access Key ID and Secret Access Key (the secret is shown once), not the token's value."),
                              Field("secret_access_key", "Secret access key", kind: .secret),
                              Field(r2AccountKey, "Account ID", "or the S3 API address",
                                    help: "Cloudflare › R2 shows it (Account details); the bucket's S3 API address works too.", local: true),
                              Field(r2JurisdictionKey, "Jurisdiction", kind: .choice([Field.Choice("", "None (most buckets)"), Field.Choice("eu", "European Union"),
                                                                                      Field.Choice("fedramp", "FedRAMP"), Field.Choice("us", "United States")]),
                                    optional: true, help: "a bucket created in a jurisdiction is reached only through that jurisdiction's address.", local: true),
                              bucketField()],
                     browserSignIn: false, pathHint: "bucket/folder",
                     note: "No egress fee: read-back costs nothing but time. An “Object Read & Write” token cannot list your buckets: give the bucket.",
                     providerHash: "md5"),
        CloudService(id: "b2", title: "Backblaze B2", type: "b2", fixed: [:],
                     fields: [Field("account", "Application key ID",
                                    help: "Backblaze › Application Keys › Add a New Application Key, Read and Write. Limited to one bucket, tick “Allow List All Bucket Names” or give the bucket. The key is shown once."),
                              Field("key", "Application key", kind: .secret), bucketField()],
                     browserSignIn: false, pathHint: "bucket/folder", note: "B2 keeps a SHA-1 of every file.", providerHash: "sha1"),
        CloudService(id: "scaleway", title: "Scaleway", type: "s3", fixed: s3Fixed.merging(["provider": "Scaleway"]) { $1 },
                     fields: keys + [regions("scaleway_region", scalewayRegions.map { ($0.region, "\($0.label) (\($0.region))", ["region": $0.region, "endpoint": $0.endpoint]) }),
                                     Field("region", "Region code", "fr-par", shownWhen: ("scaleway_region", [otherChoice])),
                                     Field("endpoint", "Endpoint", "s3.REGION.scw.cloud", shownWhen: ("scaleway_region", [otherChoice])),
                                     bucketField()],
                     browserSignIn: false, pathHint: "bucket/folder",
                     note: "Keys: Scaleway console › IAM › API keys; the key must be allowed on Object Storage in the bucket's project.",
                     providerHash: "md5"),
        CloudService(id: "ovh", title: "OVHcloud Object Storage", type: "s3", fixed: s3Fixed.merging(["provider": "OVHcloud"]) { $1 },
                     fields: keys + [regions("ovh_region", ovhRegions.map { ($0.region, "\($0.label) (\($0.region))", ["region": $0.region, "endpoint": $0.endpoint]) }),
                                     Field("region", "Region code", "gra", shownWhen: ("ovh_region", [otherChoice])),
                                     Field("endpoint", "Endpoint", "s3.REGION.io.cloud.ovh.net", shownWhen: ("ovh_region", [otherChoice])),
                                     bucketField()],
                     browserSignIn: false, pathHint: "bucket/folder",
                     note: "Keys: an S3 user (Control Panel › Object Storage › Users); its secret is shown once. The user needs a role on the bucket.",
                     providerHash: "md5"),
        CloudService(id: "s3other", title: "MinIO / other S3", type: "s3", fixed: s3Fixed.merging(["provider": "Other"]) { $1 },
                     fields: keys + [Field("endpoint", "Endpoint", "https://s3.example.com",
                                           help: "the server's address with its scheme and port: https://s3.example.com or http://192.168.1.10:9000."),
                                     Field("region", "Region", "us-east-1", optional: true), bucketField()],
                     browserSignIn: false, pathHint: "bucket/folder",
                     note: "Any S3-compatible storage: MinIO, Ceph, a NAS's S3 service… A server with a self-signed certificate cannot be used.",
                     providerHash: "md5"),
        CloudService(id: "drive", title: "Google Drive", type: "drive", fixed: ["scope": "drive"],
                     fields: [Field("client_id", "OAuth client ID", "…apps.googleusercontent.com",
                                    help: "rclone's shared Google client is being retired in 2026: make your own in the Google Cloud console › APIs & Services. 1. Enable the Google Drive API. 2. OAuth consent screen: add the scopes …/auth/docs, …/auth/drive and …/auth/drive.metadata.readonly, add your Google address as a test user, then publish the app (Audience › Publish app): left in Testing, the sign-in expires after 7 days. 3. Credentials › Create OAuth client ID, type Desktop app. See rclone.org/drive/#making-your-own-client-id."),
                              Field("client_secret", "OAuth client secret", kind: .secret,
                                    help: "at sign-in Google warns that the app is not verified: it is your own app, choose Advanced, then go on to it."),
                              Field(driveLocationKey, "Folder or shared drive", "empty: all of My Drive", optional: true,
                                    help: "empty for all of My Drive (pick the folder with Browse… when adding the destination). To keep the account to one folder, even one shared with you, paste its address (drive.google.com/drive/folders/…) or its ID; a shared drive's address makes the account that shared drive."),
                              Field(pickSharedDriveKey, "Choose a shared drive after signing in", kind: .toggle, local: true)],
                     browserSignIn: true, pathHint: "Rushes/PROJECT",
                     note: "Google limits uploads to about 750 GB per Google account per day; a bigger day stops until the next one and resumes.",
                     providerHash: "md5"),
        CloudService(id: "onedrive", title: "OneDrive / SharePoint", type: "onedrive", fixed: [:], fields: [],
                     browserSignIn: true, pathHint: "Rushes/PROJECT",
                     note: "Files up to 250 GiB; a file's whole path must stay under 400 characters. OneDrive keeps a QuickXorHash of every file. A work or school account may need its administrator to allow rclone (“Need admin approval”).",
                     providerHash: "quickxor"),
        CloudService(id: "dropbox", title: "Dropbox", type: "dropbox", fixed: [:], fields: [], browserSignIn: true,
                     pathHint: "Rushes/PROJECT",
                     note: "Dropbox keeps its own content hash of every file. Dropbox Business team folders start with a slash: /Team folder/….",
                     providerHash: "dropbox"),
        CloudService(id: "box", title: "Box", type: "box", fixed: [:], fields: [], browserSignIn: true,
                     pathHint: "Rushes/PROJECT",
                     note: "Box keeps a SHA-1 of every file. With single sign-on (SSO), first set a Box password (Box › Account settings) and sign in with it. Unused for 60 days, the sign-in expires.",
                     providerHash: "sha1"),
        CloudService(id: "pcloud", title: "pCloud", type: "pcloud", fixed: [:], fields: [], browserSignIn: true,
                     pathHint: "Rushes/PROJECT", note: "pCloud keeps a SHA-1 of every file. Your EU or US data region is detected at sign-in.",
                     providerHash: "sha1"),
        CloudService(id: "nextcloud", title: "Nextcloud", type: "webdav", fixed: ["vendor": "nextcloud"],
                     fields: [Field("url", "Nextcloud address", "https://cloud.example.com",
                                    help: "the server's address is enough; the WebDAV address from Files › Settings works too (old …/remote.php/webdav/ or …/remote.php/dav/files/USER/)."),
                              Field("user", "User", help: "your Nextcloud user name, as in the WebDAV address (…/dav/files/USER/): it can differ from the e-mail you sign in with."),
                              Field("pass", "App password", kind: .secret,
                                    help: "needed with two-factor authentication: Nextcloud › Settings › Security › Devices & sessions › Create new app password. It is shown once.")],
                     browserSignIn: false, pathHint: "Rushes/PROJECT", note: "Nextcloud keeps the SHA-1 rclone sends; read-back is the stronger check.",
                     providerHash: "sha1"),
        CloudService(id: "webdav", title: "WebDAV", type: "webdav", fixed: [:],
                     fields: [Field("vendor", "Server type", kind: .choice([Field.Choice("other", "Other WebDAV server"), Field.Choice("owncloud", "ownCloud 10"),
                                                                            Field.Choice("infinitescale", "ownCloud Infinite Scale"), Field.Choice("fastmail", "Fastmail Files"),
                                                                            Field.Choice("sharepoint", "SharePoint Online"),
                                                                            Field.Choice("sharepoint-ntlm", "SharePoint on-premises (NTLM)")]),
                                    help: "ownCloud: the WebDAV address from its settings (…/remote.php/webdav/). Fastmail: https://webdav.fastmail.com/, your e-mail and an app password with Files (WebDAV) access. SharePoint on-premises: user DOMAIN\\user."),
                              Field("url", "Address", "https://dav.example.com/"), Field("user", "User", optional: true),
                              Field("pass", "Password", kind: .secret, optional: true)],
                     browserSignIn: false, pathHint: "folder", note: "Plain WebDAV keeps no checksum: every file is read back. A server with a self-signed certificate cannot be used.",
                     providerHash: ""),
        CloudService(id: "sftp", title: "SFTP / SSH server", type: "sftp", fixed: [:],
                     fields: [Field("host", "Host", "server.example.com", help: "the server's name or address only: no sftp://, no user@, no :port."),
                              Field("user", "User"),
                              Field("port", "Port", "22", optional: true),
                              Field("key_file", "Private key file", "~/.ssh/id_ed25519", optional: true,
                                    help: "a key is better than a password. Give the private key, not the .pub file."),
                              Field("key_file_pass", "Key passphrase", kind: .secret, optional: true, help: "if the key has one (kept encrypted)."),
                              Field("pass", "Password", kind: .secret, optional: true)],
                     browserSignIn: false, pathHint: "/srv/rushes/PROJECT",
                     note: "The first connection shows the server's fingerprint: compare it with the one its administrator gives you. With shell access, the server computes MD5/SHA-1 itself (md5sum, sha1sum): the provider checksum then reads the server's disk.",
                     providerHash: "md5"),
        CloudService(id: "ftp", title: "FTP / FTPS", type: "ftp", fixed: [:],
                     fields: [Field("host", "Host", "ftp.example.com"), Field("user", "User"), Field("pass", "Password", kind: .secret),
                              Field("ftp_security", "Security", kind: .choice([Field.Choice("plain", "Plain FTP (not encrypted)"),
                                                                              Field.Choice("explicit", "FTPS, explicit (usually port 21)", sets: ["explicit_tls": "true"]),
                                                                              Field.Choice("implicit", "FTPS, implicit (usually port 990)", sets: ["tls": "true"])]),
                                    local: true),
                              Field("port", "Port", "21", optional: true),
                              Field("no_check_certificate", "Trust a self-signed certificate", kind: .toggle,
                                    help: "only for a server you know: its certificate is then not checked.", shownWhen: ("ftp_security", ["explicit", "implicit"]))],
                     browserSignIn: false, pathHint: "folder", note: "FTP keeps no checksum: every file is read back. The server must allow passive mode.",
                     providerHash: ""),
        CloudService(id: "icloud", title: "iCloud Drive", type: "iclouddrive", fixed: [:],
                     fields: [Field("apple_id", "Apple Account", "name@icloud.com"),
                              Field("password", "Password", kind: .secret, help: "your Apple Account password: app-specific passwords do not work.")],
                     browserSignIn: false, pathHint: "Rushes/PROJECT",
                     note: "Needs “Access iCloud Data on the Web” on (iPhone › Settings › your name › iCloud). A two-factor code is asked next; with Advanced Data Protection, also approve the request on a trusted device. Apple asks again about every 30 days.",
                     providerHash: ""),
        CloudService(id: "proton", title: "Proton Drive", type: "protondrive", fixed: [:],
                     fields: [Field("username", "User", "name@proton.me"), Field("password", "Password", kind: .secret),
                              Field("2fa", "Two-factor code", "6 digits", optional: true,
                                    help: "the current code from your authenticator, not a recovery code: the account is tested right after Create, while it is valid."),
                              Field("mailbox_password", "Mailbox password", kind: .secret, optional: true, help: "only if your Proton account has two passwords."),
                              Field("otp_secret_key", "Two-factor secret", kind: .secret, optional: true,
                                    help: "for a lasting setup: the key shown as text when you set up the authenticator; rclone then makes the codes itself.")],
                     browserSignIn: false, pathHint: "Rushes/PROJECT",
                     note: "rclone's Proton Drive support is in beta. Sign in once at drive.proton.me first, so your keys exist. Proton may ask for a CAPTCHA: solve it in the browser, then test again.",
                     providerHash: "sha1"),
        CloudService(id: "azure", title: "Azure Blob Storage", type: "azureblob", fixed: ["no_check_container": "true"],
                     fields: [Field("azure_auth", "Sign in with", kind: .choice([Field.Choice("key", "Storage account and access key"), Field.Choice("sas", "SAS link")]),
                                    local: true),
                              Field("account", "Storage account", shownWhen: ("azure_auth", ["key"])),
                              Field("key", "Access key", kind: .secret, help: "Azure portal › Storage account › Access keys (key1).", shownWhen: ("azure_auth", ["key"])),
                              Field("sas_url", "SAS link", kind: .secret,
                                    help: "Storage browser › the container › Generate SAS, allowing read, write and list, valid long enough: it expires.",
                                    shownWhen: ("azure_auth", ["sas"])),
                              bucketField("Container")],
                     browserSignIn: false, pathHint: "container/folder", note: "The storage account's firewall must let this Mac in.", providerHash: "md5"),
    ]

    public static func named(_ id: String) -> CloudService? { all.first { $0.id == id } }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}


/// Where a Google Drive account points, from what an operator pastes: a folder's or a shared drive's
/// address in the browser, or the bare ID.
public enum GoogleDriveLocation: Equatable, Sendable {
    case myDrive
    case folder(String)
    case sharedDrive(String)

    /// Shared drives' IDs are 19 characters starting with "0A"; folders' are longer (33 starting with
    /// "1", 28 starting with "0B" for old ones). Nil for anything that is neither.
    public static func parse(_ s: String) -> GoogleDriveLocation? {
        var id = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.contains("/") || id.contains("?") {
            guard let url = URL(string: id.hasPrefix("http") ? id : "https://" + id),
                  url.host?.lowercased() == "drive.google.com" else { return nil }
            let parts = url.pathComponents
            if parts.contains("my-drive") { return .myDrive }
            if let i = parts.firstIndex(of: "folders"), i + 1 < parts.count {
                id = parts[i + 1]
            } else if let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value {
                id = q
            } else {
                return nil
            }
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard (10...100).contains(id.count), id.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return id.count == 19 && id.hasPrefix("0A") ? .sharedDrive(id) : .folder(id)
    }
}
