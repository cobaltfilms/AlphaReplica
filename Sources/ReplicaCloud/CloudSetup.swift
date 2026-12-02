import Foundation
import Security

/// The password that encrypts AlphaReplica's rclone config, in the login keychain (service
/// `be.cobaltfilms.alphareplica`, account `rclone-config`). Created once, at random; never shown,
/// never written to a file, handed to rclone through its stdin.
public enum CloudKeychain {
    public static let service = "be.cobaltfilms.alphareplica"
    public static let account = "rclone-config"

    public static func password() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// The existing password, or a new random one stored first. Nil if the keychain refuses.
    public static func passwordCreatingIfNeeded() -> String? {
        if let p = password() { return p }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let pw = Data(bytes).base64EncodedString()
        let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                  kSecAttrAccount as String: account, kSecValueData as String: Data(pw.utf8),
                                  kSecAttrLabel as String: "AlphaReplica cloud accounts (rclone config)"]
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { return password() }
        return password() == pw ? pw : nil
    }
}

extension Rclone {
    /// rclone with AlphaReplica's own encrypted config, ready to use (the config is created on first
    /// use). `configURL` other than the default (CLI `--rclone-config`) is used as it is, unencrypted
    /// unless rclone asks: an operator's own rclone.conf, for instance.
    public static func standard(configURL: URL? = nil) throws -> Rclone {
        guard let exe = locate() else { throw CloudError.rcloneMissing }
        if let u = configURL { return Rclone(executable: exe, config: RcloneConfig(url: u, password: nil)) }
        let fm = FileManager.default
        let url = RcloneConfig.defaultURL
        var pw = CloudKeychain.password()
        if pw == nil {
            // A config without its password would never open again: only a missing file gets a new one.
            if fm.fileExists(atPath: url.path), ((try? Data(contentsOf: url))?.count ?? 0) > 0 {
                throw CloudError.config("\(url.path) exists but the keychain has no password for it (item “\(CloudKeychain.account)”). It was left as it is.")
            }
            pw = CloudKeychain.passwordCreatingIfNeeded()
        }
        guard let pw else { throw CloudError.config("the keychain refused to keep the password of the cloud accounts") }
        let r = Rclone(executable: exe, config: RcloneConfig(url: url, password: pw))
        try CloudAccounts.prepare(r)
        return r
    }
}

extension CloudTarget {
    /// "wasabi:bucket/PEX" → remote "wasabi", path "bucket/PEX"; "/Volumes/X/folder" → a local folder.
    /// Nil for anything else (a relative path, an inline backend such as ":sftp,host=…:").
    public static func parse(_ s: String) -> CloudTarget? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("/") { return CloudTarget(remote: "", path: t) }
        guard let colon = t.firstIndex(of: ":") else { return nil }
        let name = String(t[..<colon])
        guard isValidRemoteName(name) else { return nil }
        let target = CloudTarget(remote: name, path: String(t[t.index(after: colon)...]))
        return target.problem == nil ? target : nil
    }
}
