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
        public var id: String { key }

        public init(_ key: String, _ label: String, _ placeholder: String = "", kind: Kind = .text, optional: Bool = false, help: String = "") {
            self.key = key; self.label = label; self.placeholder = placeholder; self.kind = kind; self.optional = optional; self.help = help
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

    /// Settings handed to `rclone config create`.
    public func parameters(_ values: [String: String]) -> [String: String] {
        var p = fixed
        for f in fields {
            let v = (values[f.key] ?? "").trimmingCharacters(in: f.kind == .secret ? [] : .whitespacesAndNewlines)
            if !v.isEmpty { p[f.key] = v }
        }
        return p
    }

    /// The required fields still empty.
    public func missing(_ values: [String: String]) -> [Field] {
        fields.filter { !$0.optional && $0.kind != .toggle && (values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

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
                              Field("team_drive", "Shared drive ID", "leave empty for My Drive", optional: true)],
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
                     fields: [Field("url", "WebDAV address", "https://cloud.example.com/remote.php/dav/files/USER/"),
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
