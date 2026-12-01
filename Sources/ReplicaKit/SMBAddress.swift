import Foundation

/// An SMB share address as the operator typed it. "smb://user:password@server/share" works in
/// Finder, but a password in the address would end up in settings.json, in the keychain item's
/// name and on screen; AlphaReplica keeps only "smb://server/share" and the user name, and the
/// password goes to the keychain.
public enum SMBAddress {
    /// ("smb://server/share", user, password) — user and password nil when the address has none.
    public static func split(_ text: String) -> (url: String, user: String?, password: String?) {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard var c = URLComponents(string: t), c.user != nil || c.password != nil else { return (t, nil, nil) }
        let user = c.user.flatMap { $0.isEmpty ? nil : $0 }, password = c.password
        c.user = nil
        c.password = nil
        return (c.string ?? t, user, password)
    }

    /// The address to show or log: never its password.
    public static func redacted(_ text: String) -> String {
        guard var c = URLComponents(string: text), c.password != nil else { return text }
        c.password = nil
        return c.string ?? "smb://…"
    }
}
