import Foundation
import Security
import NetFS
import CoreServices
import UserNotifications
import ReplicaKit

// MARK: - Keychain

/// Passwords and tokens live in the login keychain, never in settings.json.
enum Keychain {
    static let service = "be.cobaltfilms.alphareplica"

    @discardableResult
    static func set(_ secret: String, account: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard !secret.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(secret.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
}

// MARK: - Notifications

enum Notifier {
    /// macOS notifications need a bundled app; `swift run` has no bundle identifier.
    static var available: Bool { Bundle.main.bundleIdentifier != nil }

    static func requestPermission() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// The self-test and snapshots set this: nothing is sent and the keychain is not read.
    nonisolated(unsafe) static var offline = false

    /// macOS notification + ntfy + webhook, as configured.
    static func post(title: String, body: String, failure: Bool, settings: NotificationSettings) {
        guard !offline else { return }
        if available {
            let c = UNMutableNotificationContent()
            c.title = title; c.body = body; c.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        }
        guard failure ? settings.onFailure : settings.onSealed else { return }
        if let req = ntfyRequest(title: title, body: body, failure: failure, settings: settings) {
            URLSession.shared.dataTask(with: req).resume()
        }
        if let req = webhookRequest(title: title, body: body, settings: settings) {
            URLSession.shared.dataTask(with: req).resume()
        }
        if !settings.mailTo.isEmpty, Mailer.problem(settings) == nil {
            Task.detached(priority: .utility) {
                do { try Mailer.send(title: title, body: body, settings: settings, password: Keychain.get(Mailer.account) ?? "") }
                catch { NSLog("AlphaReplica: e-mail not sent: \(error)") }
            }
        }
    }

    /// The webhook address: in the keychain since the security review; an address saved by an earlier
    /// version in settings.json is still honoured (and left there) until it is edited.
    static func webhookURL(_ s: NotificationSettings) -> String {
        if let k = Keychain.get(webhookAccount), !k.isEmpty { return k }
        return s.webhookURL
    }
    static let webhookAccount = "webhook-url"

    /// Servers are https (http only to this Mac): the token, the topic and file names travel in the request.
    static func ntfyRequest(title: String, body: String, failure: Bool, settings s: NotificationSettings) -> URLRequest? {
        let topic = s.ntfyTopic.trimmingCharacters(in: .whitespaces)
        guard !topic.isEmpty, var u = SecureURL.acceptable(s.ntfyServer, defaultScheme: "https") else { return nil }
        u.appendPathComponent(topic)
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.httpBody = Data(body.utf8)
        // Header values must be ASCII-safe; ntfy reads RFC 2047 for anything else.
        r.setValue(title.unicodeScalars.allSatisfy(\.isASCII) ? title : "=?UTF-8?B?\(Data(title.utf8).base64EncodedString())?=", forHTTPHeaderField: "Title")
        r.setValue(failure ? "warning" : "white_check_mark", forHTTPHeaderField: "Tags")
        r.setValue(failure ? "high" : "default", forHTTPHeaderField: "Priority")
        if let token = Keychain.get("ntfy-token"), !token.isEmpty { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return r
    }

    static func webhookRequest(title: String, body: String, settings s: NotificationSettings) -> URLRequest? {
        guard let u = SecureURL.acceptable(webhookURL(s)) else { return nil }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["text": "*\(title)*\n\(body)"])
        return r
    }

    /// For the "Send test" button: waits for the answer and reports it.
    static func test(_ s: NotificationSettings) async -> String {
        var lines: [String] = []
        if !s.ntfyTopic.isEmpty, let why = SecureURL.problem(s.ntfyServer, defaultScheme: "https") { lines.append("ntfy: not sent — \(why)") }
        if let why = SecureURL.problem(webhookURL(s)) { lines.append("Webhook: not sent — \(why)") }
        for (name, req) in [("ntfy", ntfyRequest(title: "AlphaReplica test", body: "Notifications reach this device.", failure: false, settings: s)),
                            ("Webhook", webhookRequest(title: "AlphaReplica test", body: "Notifications reach this channel.", settings: s))] {
            guard let req else { continue }
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                lines.append((200..<300).contains(code) ? "\(name): sent" : "\(name): server answered \(code)")
            } catch { lines.append("\(name): \(error.localizedDescription)") }
        }
        if let p = Mailer.problem(s) { lines.append("E-mail: not sent — \(p)") }
        else if !s.mailTo.isEmpty {
            lines.append(await Task.detached {
                do { try Mailer.send(title: "AlphaReplica test", body: "Notifications reach this address.", settings: s, password: Keychain.get(Mailer.account) ?? ""); return "E-mail: sent" }
                catch { return "E-mail: \(error)" }
            }.value)
        }
        return lines.isEmpty ? "Nothing to test: fill in an ntfy topic, a webhook or an e-mail address." : lines.joined(separator: " · ")
    }
}

// MARK: - SMB

enum SMB {
    struct MountError: Error, CustomStringConvertible { let description: String }

    /// The keychain item that holds a share's password.
    static func keychainAccount(for urlString: String) -> String { "smb:" + urlString.lowercased() }

    /// Mount `smb://server/share` without any system dialog. Returns the mount point.
    /// The password, when given, is stored in the keychain under the share URL.
    static func mount(_ urlString: String, user: String?, password: String?) throws -> URL {
        guard let url = URL(string: urlString), url.scheme?.lowercased() == "smb" else {
            throw MountError(description: "Use the form smb://server/share.")
        }
        let account = keychainAccount(for: urlString)
        let pw = password ?? Keychain.get(account)
        if let p = password, !p.isEmpty { Keychain.set(p, account: account) }
        let openOptions = NSMutableDictionary()
        openOptions[kNAUIOptionKey] = kNAUIOptionNoUI
        if user == nil || user!.isEmpty { openOptions[kNetFSUseGuestKey] = true }
        var mountpoints: Unmanaged<CFArray>?
        let rc = NetFSMountURLSync(url as CFURL, nil, (user?.isEmpty == false ? user : nil) as CFString?, pw as CFString?,
                                   openOptions as CFMutableDictionary, nil, &mountpoints)
        if rc == EEXIST, let existing = mountedPath(for: url) { return existing }
        guard rc == 0, let arr = mountpoints?.takeRetainedValue() as? [String], let first = arr.first else {
            throw MountError(description: rc == EAUTH || rc == 80 ? "The server refused the user name or password."
                                                                  : "Could not mount \(SMBAddress.redacted(urlString)) (error \(rc)).")
        }
        return URL(fileURLWithPath: first, isDirectory: true)
    }

    /// The local mount point of an already mounted share, if any.
    static func mountedPath(for url: URL) -> URL? {
        let share = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&buf, MNT_NOWAIT)
        guard n > 0, let b = buf else { return nil }
        for i in 0..<Int(n) {
            var m = b[i]
            let from = withUnsafePointer(to: &m.f_mntfromname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            let on = withUnsafePointer(to: &m.f_mntonname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            if from.lowercased().hasSuffix("/" + share), from.lowercased().contains(url.host?.lowercased() ?? "\u{0}") {
                return URL(fileURLWithPath: on, isDirectory: true)
            }
        }
        return nil
    }
}

// MARK: - Folder watching

/// FSEvents on one folder, coalesced: calls `onChange` at most every `latency` seconds.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let path: String
    private let onChange: () -> Void

    init(path: String, latency: TimeInterval = 2, onChange: @escaping () -> Void) {
        self.path = path
        self.onChange = onChange
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue().onChange()
        }
        stream = FSEventStreamCreate(nil, cb, &ctx, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer))
        if let s = stream {
            FSEventStreamSetDispatchQueue(s, .main)
            FSEventStreamStart(s)
        }
    }

    deinit {
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
    }

    /// relative path → size for every visible regular file (what SettleTracker compares).
    static func listing(_ root: URL) -> [String: UInt64] {
        var out: [String: UInt64] = [:]
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles])
        let base = root.standardizedFileURL.path
        while let u = e?.nextObject() as? URL {
            if u.lastPathComponent == "ascmhl" { e?.skipDescendants(); continue }
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
            out[String(u.standardizedFileURL.path.dropFirst(base.count + 1))] = UInt64(v.fileSize ?? 0)
        }
        return out
    }
}
