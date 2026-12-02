// Taken from AlphaShared 1.6.2 (Sources/AlphaSub/Core/UpdateHelperScript.swift) and AlphaNote's
// updater (security branch 2026-12-01: never quit when the app cannot replace itself; always
// relaunch an app). Kept in step with them; replaced by the AlphaShared package once that is public.
import Foundation
import Darwin

/// The helper that swaps the app bundle once the app has quit (L7).
///
/// Every path reaches it as a positional argument — never spliced into the
/// script's text, where a quote or `$(…)` in a path was shell syntax — and it
/// logs to a per-user temporary file with a random name rather than a fixed
/// `/tmp/…-update-<pid>.log` another account could plant a link at.
///
/// Whatever happens, an app is relaunched: the new one if everything passes,
/// otherwise the one that was installed (an invalid PID, a bundle that cannot
/// be moved aside, a failed copy, a copy that fails its signature check, a
/// relaunch that fails).
public enum UpdateHelperScript {

    /// `$1` PID to wait for, `$2` installed bundle, `$3` verified replacement,
    /// `$4` log file, `$5` code requirement the installed copy must satisfy,
    /// `$6` program that launches the result.
    ///
    /// Quarantine: the replacement is verified (signature, Team ID,
    /// notarization) BEFORE this runs, and the copy is checked again against
    /// the same requirement once it is in place; a Developer ID, notarized
    /// bundle opens under Gatekeeper with or without the attribute, so it is
    /// left as it is.
    public static let text = #"""
    #!/bin/bash
    set -u
    pid="$1"; dest="$2"; new="$3"; log="$4"; requirement="$5"; launch="${6:-/usr/bin/open}"
    # An unwritable log never stops the swap: an app must be relaunched whatever happens.
    if ! : >>"$log" 2>/dev/null; then log=/dev/null; fi
    exec >>"$log" 2>&1
    relaunch_installed() {
        echo "$(date): $1: relaunching the installed version"
        "$launch" -n "$dest"
        exit 1
    }
    case "$pid" in ''|*[!0-9]*) relaunch_installed "invalid pid" ;; esac
    echo "$(date): update helper started, waiting for PID $pid to exit"
    waited=0
    while kill -0 "$pid" 2>/dev/null; do
        sleep 0.5
        waited=$((waited + 1))
        if [ "$waited" -ge 60 ]; then
            echo "$(date): timed out waiting for PID $pid, forcing quit"
            kill -9 "$pid" 2>/dev/null
            sleep 1
            break
        fi
    done
    # Extra sleep so the OS fully releases file locks on the old binary.
    sleep 1
    old="$dest.old"
    rm -rf -- "$old"
    echo "$(date): moving the installed bundle aside"
    mv -- "$dest" "$old" || relaunch_installed "could not move the installed bundle aside"
    restore() {
        echo "$(date): $1: restoring the previous version"
        rm -rf -- "$dest"
        if mv -- "$old" "$dest"; then "$launch" -n "$dest"; else echo "could not restore"; "$launch" -n "$old"; fi
        exit 1
    }
    echo "$(date): copying the new bundle into place"
    /usr/bin/ditto "$new" "$dest" || restore "copy failed"
    # The same requirement the app checked, on the copy that is now installed.
    /usr/bin/codesign --verify --strict --deep -R "=$requirement" "$dest" || restore "signature check failed"
    echo "$(date): launching the new version"
    # -n: with another copy of the app running (a test build, a second
    # install), a plain `open` brings THAT one forward and the updated
    # bundle never starts.
    "$launch" -n "$dest" || restore "relaunch failed"
    rm -rf -- "$old" "$new"
    rm -f -- "$0"
    echo "$(date): done"
    """#

    /// `/bin/bash` arguments that start the script detached (a background
    /// subshell, so it outlives the app), with its arguments as arguments.
    public static func launchArguments(script: URL, pid: Int32, installed: URL,
                                       replacement: URL, log: URL, requirement: String,
                                       launcher: String = "/usr/bin/open") -> [String] {
        ["-c", #"(/bin/bash "$0" "$@" </dev/null >/dev/null 2>&1 &)"#, script.path, String(pid), installed.path,
         replacement.path, log.path, requirement, launcher]
    }

    /// Writes the script (0700) and an empty log (0600) into `directory`,
    /// both under random names.
    public static func prepare(in directory: URL) throws -> (script: URL, log: URL) {
        let script = directory.appendingPathComponent("alphareplica-update-\(UUID().uuidString).sh")
        let log = directory.appendingPathComponent("alphareplica-update-\(UUID().uuidString).log")
        try PrivateFiles.write(Data(text.utf8), to: script)
        guard chmod(script.path, 0o700) == 0 else { throw POSIXError(.EPERM) }
        try PrivateFiles.write(Data(), to: log)
        return (script, log)
    }
}

/// Can the app replace itself where it runs? The helper moves the bundle aside in its folder: that
/// folder and the bundle must be writable, and the app must not run from the read-only copy macOS
/// makes of an app never moved out of its download folder (App Translocation). Checked before the
/// download and again right before quitting: otherwise the app closed and never came back.
public enum UpdateInstallLocation {
    public enum Problem: Equatable, Sendable {
        case notAnAppBundle
        case translocated
        case notWritable(folder: String)

        public var message: String {
            switch self {
            case .notAnAppBundle:
                return "AlphaReplica is not running from an AlphaReplica.app, so it cannot replace itself. Install the new version from its release page."
            case .translocated:
                return "macOS runs AlphaReplica from a temporary read-only location (it was never moved out of its download folder), so it cannot replace itself. Install the new version from its release page, and drag AlphaReplica into Applications."
            case let .notWritable(folder):
                return "AlphaReplica cannot write in “\(folder)” (a protected folder or a read-only volume), so it cannot replace itself. Install the new version from its release page."
            }
        }
    }

    public static func problem(bundlePath: String,
                               isWritable: (String) -> Bool = { FileManager.default.isWritableFile(atPath: $0) }) -> Problem? {
        let bundle = URL(fileURLWithPath: bundlePath).standardizedFileURL
        guard bundle.pathExtension == "app" else { return .notAnAppBundle }
        if bundle.path.contains("/AppTranslocation/") { return .translocated }
        let folder = bundle.deletingLastPathComponent().path
        guard isWritable(folder), isWritable(bundle.path) else { return .notWritable(folder: folder) }
        return nil
    }
}

/// Files only this account can read (AlphaShared's `PrivateFiles.write`).
enum PrivateFiles {
    /// Writes `data` to `url` as a 0600 file that is never readable by others,
    /// not even for an instant: the bytes go into a new file created 0600
    /// (`O_EXCL`, `O_NOFOLLOW`) beside the destination, which is then renamed
    /// over it. A symbolic link at `url` is replaced, never followed.
    static func write(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var failure: Error?
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    return
                }
                offset += n
            }
        }
        if failure == nil, fchmod(fd, 0o600) != 0 {
            failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        close(fd)
        if failure == nil, rename(temp.path, url.path) != 0 {
            failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if let failure {
            unlink(temp.path)
            throw failure
        }
    }
}
