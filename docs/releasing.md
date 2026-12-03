# Releases and automatic updates

## What the app does

AlphaReplica checks for updates at launch and then every hour (it asks at most every 6 hours),
also while it keeps watching from the menu bar. *Settings (⌘,) › Updates* turns the automatic check off,
chooses the channel (Stable / Beta) and checks now; the app menu has *Check for Updates…*.

- **Where:** `https://raw.githubusercontent.com/cobaltfilms/AlphaReplica/main/appcast.json`
  (`appcast-beta.json` for the beta channel), read anonymously: no account, no token, no cookie.
  Only HTTPS redirects to GitHub's hosts are followed.
- **What is downloaded:** only a zip under `https://github.com/cobaltfilms/AlphaReplica/releases/download/`.
  An appcast naming anything else is refused before a byte is fetched.
- **What is installed:** only a bundle that is AlphaReplica (`be.cobaltfilms.alphareplica`), signed with
  a Developer ID Application certificate of the **same team as the running app**, **notarized**, and
  whose own version is the one offered and newer than the running one (a channel switch may go
  back to the build it names, and only that one). The helper that swaps the bundle checks the
  installed copy against the same requirement; whatever fails, it relaunches an app (the previous
  one if the new one does not pass).
- **When:** never while copies, cloud uploads or a tape operation are running or queued: installing
  quits AlphaReplica. The button stays disabled and says why.
- **Builds that cannot update themselves** (ad hoc or development builds, an app run from its
  download folder under App Translocation, a protected or read-only folder) open the release page
  instead and say why.

The updater is AlphaShared's (security review 2026-12-01) with AlphaNote's install-location fix,
kept in `Sources/ReplicaUpdate` because AlphaShared is not public yet; the appcast format is the
same, so the switch to the AlphaShared package is a drop-in once it is.

## Publishing a release

```bash
scripts/release.sh 0.2.0 --notes notes-0.2.0.md            # everything local; publishes nothing
scripts/release.sh 0.3.0b1 --notes notes.md --beta          # the beta channel (appcast-beta.json)
```

The script checks the tree (main, clean, a newer version), sets the version, builds and tests,
runs `NOTARIZE=1 scripts/make-app.sh` (notarytool profile `AlphaReplica-notary`, see make-app.sh),
checks the zipped app against the exact requirement the updater enforces, writes the appcast,
commits "AlphaReplica <version>" and tags `v<version>`. It then prints the publishing commands.

Publishing is a separate decision. With `--publish` the script does it in the safe order: the tag is
pushed and the GitHub release created with the zip and its SHA-256, the asset is checked to download,
and only then is `main` pushed, which is when `appcast.json` goes live and every copy sees the update.

Release notes are Markdown, shown in the update window (inline formatting; only https links are
clickable).
