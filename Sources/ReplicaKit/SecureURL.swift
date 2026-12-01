import Foundation

/// Addresses of servers AlphaReplica talks to (Cockpit, ntfy, a webhook): https, so tokens,
/// compositions and file names never cross the network in clear. Plain http is accepted only
/// for this Mac itself (localhost, 127.0.0.0/8, ::1), e.g. a tunnel or a local test server.
public enum SecureURL {
    public struct Refusal: Error, CustomStringConvertible, Equatable {
        public let description: String
        public init(_ d: String) { description = d }
    }

    /// The URL in `text`, or nil when `text` is empty. `defaultScheme` is added when none is
    /// written ("ntfy.sh" → "https://ntfy.sh"). Throws when the address is not acceptable.
    public static func parse(_ text: String, defaultScheme: String? = nil) throws -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let d = defaultScheme, !t.contains("://") { t = d + "://" + t }
        guard let u = URL(string: t), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty else {
            throw Refusal("“\(text)” is not a web address.")
        }
        switch scheme {
        case "https": return u
        case "http":
            guard isLoopback(host) else {
                throw Refusal("http:// sends tokens and file names in clear; use https:// (http is accepted only for localhost).")
            }
            return u
        default:
            throw Refusal("Use an https:// address.")
        }
    }

    /// The address if it is acceptable, nil otherwise (empty or refused).
    public static func acceptable(_ text: String, defaultScheme: String? = nil) -> URL? {
        (try? parse(text, defaultScheme: defaultScheme)) ?? nil
    }

    /// Why `text` is refused, nil when it is fine or empty. For a line under the field.
    public static func problem(_ text: String, defaultScheme: String? = nil) -> String? {
        do { _ = try parse(text, defaultScheme: defaultScheme); return nil } catch { return "\(error)" }
    }

    public static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h == "::1" { return true }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
    }
}
