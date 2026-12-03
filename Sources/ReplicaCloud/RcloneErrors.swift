import Foundation

/// rclone's error lines in plain words, for the account check, the folder browser and the
/// destination's Check. Each rule matches fragments of the first error rclone logged (case-sensitive
/// substrings, as rclone 1.76 words them; most were seen against local `rclone serve` instances, the
/// rest come from rclone's source or docs). An error no rule knows keeps rclone's own line.
public enum RcloneErrorText {
    struct Rule {
        /// Every one of these must be in the line…
        var all: [String] = []
        /// …and at least one of these (when not empty).
        var any: [String] = []
        /// Only for these backends (rclone types); empty: any.
        var backends: Set<String> = []
        var message: String
        /// rclone's line carries specifics (fingerprints, bucket names): shown under the sentence.
        var keepsDetail = false
    }

    /// The sentence for an address that answers with nothing at the account's top.
    public static let badAddress = "The address answers, but there is nothing at that path: check the address (Nextcloud: the user name in it). Or the account's top folder does not exist."

    public static func timedOut(after seconds: TimeInterval) -> String {
        "No answer within \(Int(seconds)) s: wrong address, a VPN or firewall in the way, or the server is down."
    }

    static let rules: [Rule] = [
        // SFTP
        Rule(all: ["host key mismatch for"],
             message: "The server's identity changed since this account was added. Do not go on unless its administrator confirms a new key; then remove the account and add it again.",
             keepsDetail: true),
        Rule(any: ["knownhosts: key is unknown", "knownhosts: key mismatch"],
             message: "This server is not in your known_hosts file, or its key changed."),
        Rule(all: ["private key is passphrase protected"], message: "This key needs its passphrase: type it in “Key passphrase”."),
        Rule(all: ["failed to read private key file"], message: "The key file cannot be read at that path."),
        Rule(all: ["failed to parse private key file"], message: "The key file is not a private key, or its passphrase is wrong (give the private key, not the .pub file)."),
        Rule(any: ["SSH_AUTH_SOCK not-specified", "couldn't connect to ssh-agent"],
             message: "Give a password or a key file: no ssh-agent is available to AlphaReplica."),
        Rule(all: ["Too many authentication failures"], message: "Your ssh-agent offers too many keys: choose the key file."),
        Rule(all: ["unable to authenticate, attempted methods"],
             message: "The server refused this user name, password or key. Check them; the server may accept keys only."),
        // FTP
        Rule(all: ["implicit TLS and explicit TLS are mutually incompatible"], message: "Choose either FTPS explicit or FTPS implicit."),
        Rule(all: ["failed to make FTP connection to", " 530 "], message: "The FTP server refused the user name or password."),
        // iCloud (before the generic time-outs: "timed out waiting for device approval")
        Rule(all: ["sign in failed: incorrect username or password"],
             message: "Apple refused the Apple Account or password. App-specific passwords do not work here: use your Apple Account password."),
        Rule(all: ["timed out waiting for device approval"], message: "Approve the sign-in request on your iPhone or Mac, then try again."),
        Rule(any: ["Missing PCS cookies", "requestPCS"],
             message: "Turn on “Access iCloud Data on the Web” (iPhone › Settings › your name › iCloud) and approve the request on a trusted device."),
        Rule(any: ["trust token expired", "missing icloud trust token"], message: "Apple needs you to sign in again (every 30 days)."),
        Rule(any: ["validate2FACode failed", "2FA codes can't be blank"], message: "That code was wrong or has expired: ask for a new one."),
        // Proton
        Rule(any: ["Code=9001", "please complete CAPTCHA"],
             message: "Proton wants a human check. Sign in at proton.me in your browser, solve the puzzle, then try again. Turn off any VPN."),
        Rule(any: ["Signature Verification Error", "gopenpgp: error in reading key ring"],
             message: "Use a fresh code from your authenticator (not a recovery code), and sign in once at drive.proton.me so your keys exist."),
        Rule(all: ["couldn't initialize a new proton drive instance"],
             message: "Proton refused the sign-in: check the user name, the password, a current 6-digit code, and the mailbox password if your account has two passwords."),
        // Certificates and protocols
        Rule(all: ["server gave HTTP response to HTTPS client"],
             message: "This server does not use encryption at this address: use http:// or its encrypted port (ask the administrator)."),
        Rule(all: ["first record does not look like a TLS handshake"],
             message: "The port answers, but not with encryption (TLS): wrong port, or the server does not offer this kind of connection."),
        Rule(all: ["x509: certificate signed by unknown authority"], backends: ["ftp"],
             message: "The server's certificate is not from a trusted authority (often a self-signed one). If you know this server, tick “Trust a self-signed certificate”."),
        Rule(all: ["x509: certificate signed by unknown authority"],
             message: "The server's certificate is not from a trusted authority (often a self-signed certificate on a NAS or a company server). AlphaReplica cannot trust it for this service."),
        Rule(any: ["x509: certificate is valid for", "certificate has expired"],
             message: "The server's certificate is for another name or has expired: check the address, or ask the administrator."),
        // Network
        Rule(all: ["no such host"], message: "This address does not exist. Check the server name and your internet connection."),
        Rule(all: ["connection refused"],
             message: "The server is not answering on this port. Check the port and that the server is running; a firewall may block it."),
        Rule(any: ["i/o timeout", "timeout awaiting response headers", "context deadline exceeded", "TLS handshake timeout", "Client.Timeout exceeded"],
             message: "The server did not answer in time: wrong address, a VPN or firewall in the way, or the server is down."),
        // S3 and compatibles
        Rule(all: ["InvalidAccessKeyId"], message: "This access key ID is not known to the service. Check you copied the key ID (not the secret) and that it belongs to this service."),
        Rule(all: ["SignatureDoesNotMatch"],
             message: "The secret access key is wrong (look for a space or a line break picked up when pasting), or the region does not match. Also check this Mac's clock."),
        Rule(all: ["incorrect region, the bucket is not in"], message: "The bucket is in another region: use the region shown in the bucket's properties."),
        Rule(any: ["PermanentRedirect", "must be addressed using the specified endpoint"],
             message: "This bucket lives in another region: use the endpoint of the bucket's region."),
        Rule(any: ["NoSuchBucket"], message: "This bucket does not exist for this account: check its name and region."),
        Rule(any: ["secret_access_key not found", "access_key_id not found"], message: "A key is missing."),
        Rule(all: ["Unauthorized", "401"], backends: ["s3"],
             message: "The service refused the key: check the access key ID and the secret access key (Cloudflare: not the API token's value), and that the key has not expired."),
        Rule(any: ["api error AccessDenied", "StatusCode: 403"], backends: ["s3"],
             message: "The key is valid, but this is not allowed. If only listing all buckets fails, the key is limited to some buckets: give the bucket's name. Otherwise the key needs permission to list, read and write the bucket."),
        // Backblaze B2
        Rule(all: ["you must use bucket(s)"], message: "This key only works on the bucket(s) rclone names: use one of them.", keepsDetail: true),
        Rule(all: ["failed to create bucket"], backends: ["b2"],
             message: "The key may not create buckets, and this bucket is not one it can use: check the bucket's name."),
        Rule(any: ["failed to authenticate", "bad_auth_token", "401 unauthorized"], backends: ["b2"],
             message: "Backblaze refused the key. Use an application key ID with its application key (not the account ID, and not the other way round)."),
        // Azure
        Rule(any: ["AuthenticationFailed", "Server failed to authenticate the request"],
             message: "Azure refused the key or the SAS link: check the storage account name and the key, or that the SAS link has not expired."),
        Rule(any: ["AuthorizationFailure", "AuthorizationPermissionMismatch", "This request is not authorized to perform this operation"],
             message: "Azure knows you, but this is not allowed: the SAS link lacks a permission, or the storage account's firewall blocks this Mac."),
        // Browser sign-ins (Google Drive, OneDrive, Dropbox, Box, pCloud)
        Rule(any: ["has not been used in project", "accessNotConfigured"],
             message: "The Google Drive API is not enabled in the project of this client ID. Enable it in the Google Cloud console, wait a few minutes, then test again."),
        Rule(any: ["userRateLimitExceeded", "rateLimitExceeded"], message: "Google is slowing requests down: try again in a while."),
        Rule(all: ["invalid_grant"],
             message: "The sign-in has expired or was revoked: sign in again. (Google: an app left in “Testing” signs you out after 7 days; publish it.)"),
        Rule(any: ["invalid_client", "unauthorized_client", "invalid_scope"],
             message: "The service refused the client ID or secret: copy them again (Google: an OAuth client of type Desktop app, with the Drive scopes on the consent screen)."),
        Rule(all: ["token expired and there's no refresh token"], message: "The sign-in cannot be renewed: sign in again."),
        Rule(all: ["failed to start auth webserver"], message: "Another sign-in (or another program) is using port 53682. Close it and try again."),
        Rule(all: ["oauth authentication was cancelled"], message: "Sign-in cancelled."),
        Rule(all: ["Invalid refresh token"], backends: ["box"],
             message: "The Box sign-in expired (not used for 60 days, or used on two Macs): sign in again."),
        // WebDAV, Nextcloud
        Rule(all: ["the remote url looks incorrect"],
             message: "Use the address …/remote.php/dav/files/USER/ (the server's address is enough: AlphaReplica completes it)."),
        Rule(all: ["401 Unauthorized"], backends: ["webdav"],
             message: "Wrong user name or password. Nextcloud with two-factor authentication needs an app password (Settings › Security › Devices & sessions)."),
    ]

    /// The plain sentence for one of rclone's error lines, or nil when no rule knows it.
    public static func plain(_ line: String, backend: String = "") -> String? {
        for r in rules {
            if !r.backends.isEmpty && !r.backends.contains(backend) { continue }
            guard r.all.allSatisfy({ line.contains($0) }) else { continue }
            if !r.any.isEmpty && !r.any.contains(where: { line.contains($0) }) { continue }
            return r.keepsDetail ? r.message + "\n" + line : r.message
        }
        return nil
    }

    /// What to tell the operator: the plain sentence, or rclone's own line.
    public static func describe(_ line: String, backend: String = "") -> String {
        plain(line, backend: backend) ?? line
    }

    /// rclone's line without the wrappers it adds around the cause.
    static func strip(_ s: String) -> String {
        var t = s
        // Failed to create file system for "name:": NewFs: …
        if t.hasPrefix("Failed to create file system for "), let r = t.range(of: "\": ") { t = String(t[r.upperBound...]) }
        for p in ["NewFs: ", "error listing: ", "error in ListJSON: "] where t.hasPrefix(p) { t = String(t.dropFirst(p.count)) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Rclone.Output {
    /// The first error rclone logged, without its wrappers ("Failed to create file system for…",
    /// "error listing:"). The "context canceled" that follows an interruption is skipped when
    /// anything else was said; nil when rclone logged no error.
    public var firstError: String? {
        let lines = errors.map { RcloneErrorText.strip($0.message) }.filter { !$0.isEmpty }
        return lines.first { !$0.contains("context canceled") } ?? lines.first
    }

    /// What went wrong, for the operator: a time-out, the plain sentence for rclone's first error, or
    /// that line itself.
    public func explanation(backend: String = "") -> String {
        if timedOut, let t = timeout {
            let base = RcloneErrorText.timedOut(after: t)
            if let e = firstError, !e.contains("context canceled") { return base + "\n" + e }
            return base
        }
        guard let e = firstError else { return failureSummary }
        return RcloneErrorText.describe(e, backend: backend)
    }
}
