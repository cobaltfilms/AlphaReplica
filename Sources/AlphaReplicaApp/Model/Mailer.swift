import Foundation
import ReplicaKit

/// Notifications by e-mail, through the operator's own SMTP server. macOS has no SMTP of its own; its
/// `curl` does, and gets everything (password included) on its standard input, never in its arguments.
enum Mailer {
    /// The keychain item of the password.
    static let account = "mail-password"
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// Why the settings cannot be used, nil when they can or when no e-mail is asked for.
    static func problem(_ s: NotificationSettings) -> String? {
        if s.mailServer.isEmpty && s.mailTo.isEmpty { return nil }
        guard let c = URLComponents(string: "smtp://" + s.mailServer.trimmingCharacters(in: .whitespaces)), let h = c.host, !h.isEmpty, c.path.isEmpty, c.user == nil else {
            return "Server: a name, and a port if it is not 465 (mail.example.com:587)."
        }
        for a in [s.mailFrom, s.mailTo] where !isAddress(a) { return "“\(a)” is not an e-mail address." }
        return nil
    }
    static func isAddress(_ a: String) -> Bool {
        let p = a.split(separator: "@", omittingEmptySubsequences: false)
        return p.count == 2 && p.allSatisfy { !$0.isEmpty } && a.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 32 && !"<>\"\\,;:".unicodeScalars.contains($0) }
    }

    static func message(title: String, body: String, settings s: NotificationSettings, date: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let text = Data(body.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        return ["From: AlphaReplica <\(s.mailFrom)>", "To: <\(s.mailTo)>", "Subject: =?UTF-8?B?\(Data(title.utf8).base64EncodedString())?=", "Date: \(f.string(from: date))",
                "Message-ID: <\(UUID().uuidString)@\(s.mailFrom.split(separator: "@").last ?? "localhost")>",
                "MIME-Version: 1.0", "Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: base64", "", text, ""].joined(separator: "\r\n")
    }

    /// What curl reads. TLS always, except to this Mac itself (a local relay).
    static func config(_ s: NotificationSettings, password: String, file: String) -> String {
        let server = s.mailServer.trimmingCharacters(in: .whitespaces), c = URLComponents(string: "smtp://" + server)
        let port = c?.port ?? 465, local = SecureURL.isLoopback(c?.host ?? "")
        func q(_ v: String) -> String {
            "\"" + v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").filter { !$0.isNewline } + "\""
        }
        var out = ["url = " + q("\(port == 465 ? "smtps" : "smtp")://\(c?.host ?? ""):\(port)"), "mail-from = " + q(s.mailFrom), "mail-rcpt = " + q(s.mailTo),
                   "upload-file = " + q(file), "max-time = 60", "silent", "show-error"]
        if !local { out.append("ssl-reqd") }
        if !s.mailUser.isEmpty { out.append("user = " + q("\(s.mailUser):\(password)")) }
        return out.joined(separator: "\n") + "\n"
    }

    /// Waits for the server's answer.
    static func send(title: String, body: String, settings s: NotificationSettings, password: String) throws {
        if let p = problem(s) { throw Failure(description: p) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("replica-mail-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: Data(message(title: title, body: body, settings: s).utf8), attributes: [.posixPermissions: 0o600]) else {
            throw Failure(description: "the message could not be prepared")
        }
        defer { try? FileManager.default.removeItem(at: file) }
        let p = Process(), input = Pipe(), errors = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["--disable", "--config", "-"]                // not the user's own .curlrc
        p.standardInput = input; p.standardError = errors; p.standardOutput = FileHandle.nullDevice
        try p.run()
        try input.fileHandleForWriting.write(contentsOf: Data(config(s, password: password, file: file.path).utf8))
        try input.fileHandleForWriting.close()
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw Failure(description: said.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: #"^curl: \(\d+\) "#, with: "", options: .regularExpression))
        }
    }
}
