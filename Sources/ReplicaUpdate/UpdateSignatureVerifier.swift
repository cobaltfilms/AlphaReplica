// Taken from AlphaShared 1.6.2 (Sources/AlphaSub/Core/UpdateSignatureVerifier.swift), the suite's reviewed updater (security review
// 2026-12-01). Kept in step with it; replaced by the AlphaShared package once that is public.
import Foundation
import Security

/// Proves a downloaded update was signed by the same developer as the running
/// app before it may replace it (security review 2026-12-01, H1).
///
/// The updater used to check an HTTP status, the zip's "PK" magic and the
/// bundle identifier, then copy the bundle over the running app, strip its
/// quarantine and launch it: whoever could change the appcast, or a release
/// asset it points at, could install anything on every Mac that updates.
///
/// The check is the code signature, read the way Gatekeeper reads it:
///
/// - `anchor apple generic` and the Developer ID marker OIDs — an Apple-issued
///   Developer ID Application certificate, not a development or ad hoc one;
/// - `identifier` — the running app's bundle identifier;
/// - `certificate leaf[subject.OU]` — the running app's own Team ID, taken
///   from its signature, so a fork signed by someone else cannot update an
///   official build and an official build cannot update a fork;
/// - `notarized` — Apple has seen this exact build;
///
/// validated with all architectures, nested code (frameworks, helper tools)
/// and strict validation. A build that has no Team ID itself (ad hoc, a
/// development build) has nothing to compare with, and does not update in
/// place at all — the updater opens the release page instead.
public enum UpdateSignatureVerifier {

    public enum Failure: LocalizedError, Equatable {
        /// The running app is not signed with a Team ID.
        case runningAppHasNoTeam
        /// A bundle id or team id that cannot be put in a requirement.
        case unusableIdentity(String)
        /// The downloaded bundle has no readable signature.
        case unsigned(OSStatus)
        /// The signature does not satisfy the requirement, or is broken.
        case rejected(OSStatus, String)

        public var errorDescription: String? {
            switch self {
            case .runningAppHasNoTeam:
                return "This build is not signed with a Developer ID, so it cannot install updates itself."
            case .unusableIdentity(let value):
                return "The app's identity (\(value)) cannot be checked."
            case .unsigned(let status):
                return "The downloaded update is not signed (\(status))."
            case .rejected(let status, let detail):
                return "The downloaded update's signature was rejected (\(status)). \(detail)"
            }
        }
    }

    /// Developer ID Certification Authority (intermediate) marker.
    public static let developerIDCAMarker = "1.2.840.113635.100.6.2.6"
    /// Developer ID Application (leaf) marker.
    public static let developerIDApplicationMarker = "1.2.840.113635.100.6.1.13"

    /// The code requirement an update must satisfy.
    public static func requirement(bundleIdentifier: String, teamIdentifier: String) throws -> String {
        // Both values are spliced into requirement-language text: refuse
        // anything that could close the quotes.
        let idCharacters = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-")
        guard !bundleIdentifier.isEmpty,
              bundleIdentifier.unicodeScalars.allSatisfy({ idCharacters.contains($0) })
        else { throw Failure.unusableIdentity(bundleIdentifier) }
        let teamCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard teamIdentifier.unicodeScalars.count == 10,
              teamIdentifier.unicodeScalars.allSatisfy({ teamCharacters.contains($0) })
        else { throw Failure.unusableIdentity(teamIdentifier) }
        return "anchor apple generic"
            + " and identifier \"\(bundleIdentifier)\""
            + " and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
            + " and certificate 1[field.\(developerIDCAMarker)] exists"
            + " and certificate leaf[field.\(developerIDApplicationMarker)] exists"
            + " and notarized"
    }

    /// Validation flags: every architecture, nested code, strict.
    public static var validityFlags: SecCSFlags {
        SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
    }

    /// The signing identifier and Team ID of the code at `url`, as its
    /// signature states them (not validated).
    public static func signingIdentity(ofCodeAt url: URL) -> (identifier: String?, team: String?) {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            return (nil, nil)
        }
        return signingIdentity(of: code)
    }

    private static func signingIdentity(of code: SecStaticCode) -> (identifier: String?, team: String?) {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return (nil, nil) }
        return (dictionary[kSecCodeInfoIdentifier as String] as? String,
                dictionary[kSecCodeInfoTeamIdentifier as String] as? String)
    }

    /// The running process's Team ID, from its own signature; nil for an ad
    /// hoc or unsigned build.
    public static func runningTeamIdentifier() -> String? {
        var running: SecCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running else { return nil }
        var code: SecStaticCode?
        guard SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code else { return nil }
        return signingIdentity(of: code).team
    }

    /// Throws unless the bundle at `url` is signed by `teamIdentifier` with a
    /// notarized Developer ID Application certificate, as `bundleIdentifier`.
    public static func verify(appAt url: URL, bundleIdentifier: String, teamIdentifier: String) throws {
        let text = try requirement(bundleIdentifier: bundleIdentifier, teamIdentifier: teamIdentifier)
        var requirement: SecRequirement?
        let made = SecRequirementCreateWithString(text as CFString, [], &requirement)
        guard made == errSecSuccess, let requirement else { throw Failure.rejected(made, "requirement") }

        var code: SecStaticCode?
        let opened = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard opened == errSecSuccess, let code else { throw Failure.unsigned(opened) }

        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, validityFlags, requirement, &error)
        guard status == errSecSuccess else {
            let detail = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? ""
            throw Failure.rejected(status, detail)
        }
    }
}

/// Where a person can download an update by hand: the GitHub release page of
/// the zip the appcast points at, else the releases list (`fallback`, the
/// feed's `UpdateFeed.releasesPage`). Used when this build cannot verify an
/// update itself.
public enum UpdateReleasePage {
    public static let fallback = URL(string: "https://github.com/cobaltfilms/AlphaReplica/releases")!

    public static func url(forDownload download: URL?, fallback: URL = fallback) -> URL {
        guard let download, download.scheme?.lowercased() == "https",
              download.host?.lowercased() == "github.com" else { return fallback }
        let parts = download.pathComponents.filter { $0 != "/" }
        // owner / repo / releases / download / tag / file
        guard parts.count >= 2 else { return fallback }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        if parts.count >= 5, parts[2] == "releases", parts[3] == "download" {
            components.path = "/\(parts[0])/\(parts[1])/releases/tag/\(parts[4])"
        } else {
            components.path = "/\(parts[0])/\(parts[1])/releases"
        }
        return components.url ?? fallback
    }
}
