import Foundation

/// The services AlphaReplica offers by name when adding a cloud account, each a ready-made rclone
/// backend with the few settings it needs. Anything else rclone supports is under "Other service…"
/// (a form built from `rclone config providers`).
public struct CloudService: Sendable, Identifiable, Equatable {
    public struct Field: Sendable, Equatable, Identifiable {
        public enum Kind: Sendable, Equatable { case text, secret, toggle }
        public var key: String
        public var label: String
        public var placeholder: String
        public var kind: Kind
        public var optional: Bool
        public var help: String
        /// A choice AlphaReplica acts on itself while rclone sets the account up; never handed to rclone.
        public var local: Bool
        public var id: String { key }

        public init(_ key: String, _ label: String, _ placeholder: String = "", kind: Kind = .text, optional: Bool = false, help: String = "",
                    local: Bool = false) {
            self.key = key; self.label = label; self.placeholder = placeholder; self.kind = kind; self.optional = optional; self.help = help
            self.local = local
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

    /// Settings handed to `rclone config create`. For Google Drive, the "Folder or shared drive" field
    /// (an address copied from the browser, or an ID) becomes `root_folder_id` or `team_drive`.
    public func parameters(_ values: [String: String]) -> [String: String] {
        var p = fixed
        for f in fields where !f.local {
            let v = (values[f.key] ?? "").trimmingCharacters(in: f.kind == .secret ? [] : .whitespacesAndNewlines)
            if !v.isEmpty { p[f.key] = v }
        }
        if fixed["vendor"] == "nextcloud", let url = p["url"], let dav = Self.nextcloudDAV(url, user: p["user"] ?? "") {
            p["url"] = dav
        }
        if type == "drive", let raw = p.removeValue(forKey: Self.driveLocationKey) {
            switch GoogleDriveLocation.parse(raw) {
            case .folder(let id)?: p["root_folder_id"] = id
            case .sharedDrive(let id)?: p["team_drive"] = id
            case .myDrive?, nil: break                                    // nil: refused by problem() first
            }
        }
        return p
    }

    /// The required fields still empty.
    public func missing(_ values: [String: String]) -> [Field] {
        fields.filter { !$0.optional && !$0.local && $0.kind != .toggle && (values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// What is wrong with filled-in fields (beyond missing ones), or nil.
    public func problem(_ values: [String: String], flags: [String: Bool]) -> String? {
        if fixed["vendor"] == "nextcloud" {
            let url = (values["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let user = (values["user"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !url.isEmpty, !user.isEmpty, Self.nextcloudDAV(url, user: user) == nil {
                return "Nextcloud address: the server's address (https://cloud.example.com), or the WebDAV address its Files settings show."
            }
            return nil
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

    static let driveLocationKey = "root_folder_id"
    static let pickSharedDriveKey = "pick_shared_drive"

    static let keys = [Field("access_key_id", "Access key ID"), Field("secret_access_key", "Secret access key", kind: .secret)]

    public static let all: [CloudService] = [
        CloudService(id: "aws", title: "Amazon S3", type: "s3", fixed: ["provider": "AWS"],
                     fields: keys + [Field("region", "Region", "eu-west-3")], browserSignIn: false, pathHint: "bucket/folder",
                     note: "Read-back downloads every file again: AWS bills that traffic (about $0.09 per GB). Choose the provider checksum to avoid it.",
                     providerHash: "md5"),
        CloudService(id: "wasabi", title: "Wasabi", type: "s3", fixed: ["provider": "Wasabi"],
                     fields: keys + [Field("endpoint", "Endpoint", "s3.eu-central-2.wasabisys.com")], browserSignIn: false, pathHint: "bucket/folder",
                     note: "No egress fee within Wasabi's fair-use rules: read-back is affordable.", providerHash: "md5"),
        CloudService(id: "r2", title: "Cloudflare R2", type: "s3", fixed: ["provider": "Cloudflare", "acl": "private"],
                     fields: keys + [Field("endpoint", "Endpoint", "https://<account-id>.r2.cloudflarestorage.com")], browserSignIn: false,
                     pathHint: "bucket/folder", note: "No egress fee: read-back costs nothing but time.", providerHash: "md5"),
        CloudService(id: "b2", title: "Backblaze B2", type: "b2", fixed: [:],
                     fields: [Field("account", "Key ID"), Field("key", "Application key", kind: .secret)], browserSignIn: false,
                     pathHint: "bucket/folder", note: "B2 keeps a SHA-1 of every file.", providerHash: "sha1"),
        CloudService(id: "scaleway", title: "Scaleway", type: "s3", fixed: ["provider": "Scaleway"],
                     fields: keys + [Field("region", "Region", "fr-par"), Field("endpoint", "Endpoint", "s3.fr-par.scw.cloud")],
                     browserSignIn: false, pathHint: "bucket/folder", note: "", providerHash: "md5"),
        CloudService(id: "ovh", title: "OVHcloud Object Storage", type: "s3", fixed: ["provider": "OVHcloud"],
                     fields: keys + [Field("region", "Region", "gra"), Field("endpoint", "Endpoint", "s3.gra.io.cloud.ovh.net")],
                     browserSignIn: false, pathHint: "bucket/folder", note: "", providerHash: "md5"),
        CloudService(id: "s3other", title: "MinIO / other S3", type: "s3", fixed: ["provider": "Other"],
                     fields: keys + [Field("endpoint", "Endpoint", "https://s3.example.com"), Field("region", "Region", "us-east-1", optional: true)],
                     browserSignIn: false, pathHint: "bucket/folder", note: "Any S3-compatible storage: MinIO, Ceph, a NAS's S3 service…", providerHash: "md5"),
        CloudService(id: "drive", title: "Google Drive", type: "drive", fixed: ["scope": "drive"],
                     fields: [Field("client_id", "OAuth client ID", "…apps.googleusercontent.com",
                                    help: "rclone's shared Google client is being retired in 2026: create your own (Google Cloud console › APIs › Credentials › OAuth client ID, type Desktop app; enable the Drive API). See rclone.org/drive/#making-your-own-client-id."),
                              Field("client_secret", "OAuth client secret", kind: .secret),
                              Field(driveLocationKey, "Folder or shared drive", "empty: all of My Drive", optional: true,
                                    help: "empty for all of My Drive (pick the folder with Browse… when adding the destination). To keep the account to one folder, even one shared with you, paste its address (drive.google.com/drive/folders/…) or its ID; a shared drive's address makes the account that shared drive."),
                              Field(pickSharedDriveKey, "Choose a shared drive after signing in", kind: .toggle, local: true)],
                     browserSignIn: true, pathHint: "Rushes/PROJECT",
                     note: "Google limits uploads to 750 GB per account per day; a bigger day stops until the next one and resumes.",
                     providerHash: "md5"),
        CloudService(id: "onedrive", title: "OneDrive / SharePoint", type: "onedrive", fixed: [:], fields: [],
                     browserSignIn: true, pathHint: "Rushes/PROJECT",
                     note: "Files up to 250 GB. OneDrive keeps a QuickXorHash of every file.", providerHash: "quickxor"),
        CloudService(id: "dropbox", title: "Dropbox", type: "dropbox", fixed: [:], fields: [], browserSignIn: true,
                     pathHint: "Rushes/PROJECT", note: "Dropbox keeps its own content hash of every file.", providerHash: "dropbox"),
        CloudService(id: "box", title: "Box", type: "box", fixed: [:], fields: [], browserSignIn: true,
                     pathHint: "Rushes/PROJECT", note: "Box keeps a SHA-1 of every file.", providerHash: "sha1"),
        CloudService(id: "pcloud", title: "pCloud", type: "pcloud", fixed: [:], fields: [], browserSignIn: true,
                     pathHint: "Rushes/PROJECT", note: "", providerHash: "sha1"),
        CloudService(id: "nextcloud", title: "Nextcloud", type: "webdav", fixed: ["vendor": "nextcloud"],
                     fields: [Field("url", "Nextcloud address", "https://cloud.example.com",
                                    help: "the server's address is enough; the WebDAV address from Files › Settings works too (old …/remote.php/webdav/ or …/remote.php/dav/files/USER/)."),
                              Field("user", "User"),
                              Field("pass", "App password", kind: .secret, help: "Nextcloud › Settings › Security › Devices & sessions › Create new app password.")],
                     browserSignIn: false, pathHint: "Rushes/PROJECT", note: "Nextcloud keeps the SHA-1 rclone sends; read-back is the stronger check.",
                     providerHash: "sha1"),
        CloudService(id: "webdav", title: "WebDAV", type: "webdav", fixed: ["vendor": "other"],
                     fields: [Field("url", "Address", "https://dav.example.com/"), Field("user", "User", optional: true),
                              Field("pass", "Password", kind: .secret, optional: true)],
                     browserSignIn: false, pathHint: "folder", note: "Plain WebDAV keeps no checksum: every file is read back.", providerHash: ""),
        CloudService(id: "sftp", title: "SFTP / SSH server", type: "sftp", fixed: [:],
                     fields: [Field("host", "Host", "server.example.com"), Field("user", "User"),
                              Field("port", "Port", "22", optional: true),
                              Field("key_file", "Private key file", "~/.ssh/id_ed25519", optional: true, help: "A key is better than a password."),
                              Field("pass", "Password", kind: .secret, optional: true)],
                     browserSignIn: false, pathHint: "/srv/rushes/PROJECT",
                     note: "With shell access, the server computes MD5/SHA-1 itself (md5sum, sha1sum): the provider checksum then reads the server's disk.",
                     providerHash: "md5"),
        CloudService(id: "ftp", title: "FTP / FTPS", type: "ftp", fixed: [:],
                     fields: [Field("host", "Host", "ftp.example.com"), Field("user", "User"), Field("pass", "Password", kind: .secret),
                              Field("port", "Port", "21", optional: true),
                              Field("explicit_tls", "Use TLS (FTPS, explicit)", kind: .toggle)],
                     browserSignIn: false, pathHint: "folder", note: "FTP keeps no checksum: every file is read back.", providerHash: ""),
        CloudService(id: "icloud", title: "iCloud Drive", type: "iclouddrive", fixed: [:],
                     fields: [Field("apple_id", "Apple Account", "name@icloud.com"), Field("password", "Password", kind: .secret)],
                     browserSignIn: false, pathHint: "Rushes/PROJECT",
                     note: "Needs Advanced Data Protection off and “Access iCloud Data on the Web” on. A two-factor code is asked next; Apple asks again about every 30 days.",
                     providerHash: ""),
        CloudService(id: "proton", title: "Proton Drive", type: "protondrive", fixed: [:],
                     fields: [Field("username", "User"), Field("password", "Password", kind: .secret),
                              Field("2fa", "Two-factor code", optional: true)],
                     browserSignIn: false, pathHint: "Rushes/PROJECT", note: "", providerHash: "sha1"),
        CloudService(id: "azure", title: "Azure Blob Storage", type: "azureblob", fixed: [:],
                     fields: [Field("account", "Storage account"), Field("key", "Access key", kind: .secret)],
                     browserSignIn: false, pathHint: "container/folder", note: "", providerHash: "md5"),
    ]

    public static func named(_ id: String) -> CloudService? { all.first { $0.id == id } }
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
