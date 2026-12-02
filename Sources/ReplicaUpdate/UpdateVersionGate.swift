// Taken from AlphaShared 1.6.2 (Sources/AlphaSub/Core/UpdateVersionGate.swift), the suite's reviewed updater (security review
// 2026-12-01). Kept in step with it; replaced by the AlphaShared package once that is public.
import Foundation

/// Refuses an update that would take the app backwards (review of the H1 fix,
/// 2026-12-01).
///
/// `UpdateSignatureVerifier` proves WHO built a bundle, not WHICH build it is:
/// every release this team ever notarized satisfies its requirement. Whoever
/// can change the appcast could therefore keep the download URL of a genuine
/// old release — AlphaSUB 1.8.2, AlphaDCP 1.6.1, which install whatever they
/// are served — and offer it under a higher version number. The verified
/// updater installed it, and the next "update" that old build was offered was
/// anything at all: the signature check, undone in two steps.
///
/// So the bundle's own version counts, not the appcast's. It is read from the
/// bundle's Info.plist, which the signature seals — call this only AFTER
/// `UpdateSignatureVerifier.verify` has accepted the bundle.
///
/// - The bundle is never older than the version that was offered: what the
///   operator agreed to install is what gets installed.
/// - A routine update is strictly newer than the running app.
/// - A deliberate channel switch may install a build that is not newer —
///   stable 1.8.2 from beta 1.9.0b3, beta 1.0.1b1 from stable 1.0.1 — because
///   that is what switching channels means; it is still held to the first
///   rule, and to a version the operator was shown: the bundle's version is
///   then the offered one to the letter. Nothing else holds a channel switch
///   to a version, and the first rule compares numbers, not what is read: an
///   appcast version of " 9.9.9" or "v9.9.9" counts as 0, "９.1.8.2" as
///   1.8.2; none is "newer" than the genuine 1.8.2 zip, which was installed
///   under that label.
public enum UpdateVersionGate {

    public enum Refusal: LocalizedError, Equatable {
        /// The bundle states no version.
        case unreadableVersion
        /// The bundle is an older build than the one the appcast offered.
        case olderThanOffered(bundle: String, offered: String)
        /// A routine update that is not newer than the running app.
        case notNewer(bundle: String, running: String)
        /// A channel switch to a build other than the one that was named.
        case notAsOffered(bundle: String, offered: String)

        public var errorDescription: String? {
            switch self {
            case .unreadableVersion:
                return "The downloaded update does not state its version."
            case .olderThanOffered(let bundle, let offered):
                return "The downloaded update is version \(bundle), older than the \(offered) that was offered."
            case .notNewer(let bundle, let running):
                return "The downloaded update is version \(bundle), which is not newer than the running \(running)."
            case .notAsOffered(let bundle, let offered):
                return "The downloaded update is version \(bundle), not the “\(offered)” that was offered."
            }
        }
    }

    /// `CFBundleShortVersionString` of the app at `url`, read from the file
    /// (never through `Bundle`, which caches by path).
    public static func version(ofAppAt url: URL) -> String? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleShortVersionString"] as? String
        else { return nil }
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Throws unless a bundle stating `bundleVersion` may replace an app
    /// running `running`, having been offered as `offered`.
    public static func check(bundleVersion: String?, offered: String, running: String,
                             acrossChannels: Bool) throws {
        guard let bundleVersion, !bundleVersion.isEmpty else { throw Refusal.unreadableVersion }
        if VersionComparator.isNewer(offered, than: bundleVersion) {
            throw Refusal.olderThanOffered(bundle: bundleVersion, offered: offered)
        }
        if acrossChannels {
            if bundleVersion != offered {
                throw Refusal.notAsOffered(bundle: bundleVersion, offered: offered)
            }
        } else if !VersionComparator.isNewer(bundleVersion, than: running) {
            throw Refusal.notNewer(bundle: bundleVersion, running: running)
        }
    }
}
