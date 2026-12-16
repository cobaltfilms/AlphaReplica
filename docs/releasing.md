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
runs `NOTARIZE=1 scripts/make-app.sh` (notarytool profile `AlphaReplica-notary`, see make-app.sh; when
the profile cannot be read, the app-specific password kept as its own keychain item, with `APPLE_ID=…`
given at run time, as AlphaSub's packaging does),
checks the zipped app against the exact requirement the updater enforces, writes the appcast,
commits "AlphaReplica <version>" and tags `v<version>`. It then prints the publishing commands.

Publishing is a separate decision. With `--publish` the script does it in the safe order: the tag is
pushed and the GitHub release created with the zip and its SHA-256, the asset is checked to download,
and only then is `main` pushed, which is when `appcast.json` goes live and every copy sees the update.

## Where a release is announced

Two surfaces, both from the same notes file:

1. **The update window** (and *Help › Release Notes…*) in every installed copy: the appcast and the GitHub
   release carry the notes as written (see *Release notes* below). Nothing to do beyond `release.sh`.
2. **Discord**, in the channel AlphaSUB announces in (decided 2026-12-07): a short message, not
   the notes pasted. Discord refuses a message over 2000 characters.

Steps, after a publish:

```bash
scripts/release.sh 0.3.0 --notes notes.md --publish   # … ends by writing build/discord-0.3.0.md and printing it
scripts/release.sh 0.3.0 --notes notes.md --discord-draft   # the draft alone (after publishing by hand, or to redo it)
$EDITOR build/discord-0.3.0.md                        # tighten it if needed
scripts/announce-discord.sh 0.3.0 --dry-run           # the request body; no Keychain, no network
scripts/announce-discord.sh 0.3.0                     # shows the draft, posts after an interactive "y"
```

The draft (`scripts/discord-draft.py`) is the app and version, 3 to 6 lines condensed from the notes
(their top-level bullets, or their sentences when there are fewer than three; links reduced to their
text, nested bullets left out, each line at most 200 characters), and the GitHub release URL, checked to
stay within 1900 characters. It says so when the notes give fewer than three lines: edit it then.

`announce-discord.sh` reads the webhook from the login Keychain (generic password, service
`alphasub-discord-webhook` by default; `--item <service>` for another channel), refuses a missing, empty
or over-2000-character draft, and posts with curl: the URL reaches curl on its standard input as a config
file, never in an argument list or the output; the body is built by `python3 -I` (`json.dumps`) with
`allowed_mentions: {"parse": []}`, so `@everyone` or a name in the notes pings no one. It prints the HTTP
status only, and Discord's error message on a failure. Posting is a decision taken at each release; the script
never runs from `release.sh`. `DISCORD_DRAFT_DIR` moves the drafts out of `build/` (both scripts), for tests.

## Release notes

The notes file passed with `--notes` is Markdown. It becomes the appcast's `notes` and the body of the
GitHub release `v<version>`, and users read it in two places in the app:

- **The update window** shows the notes of *every* version newer than the running one, up to the one
  offered, newest first: someone who skipped 0.2.8 and 0.2.9 sees them under 0.3.0. They come from
  GitHub's releases API (`https://api.github.com/repos/cobaltfilms/AlphaReplica/releases`, tags
  `v<version>`, drafts left out, betas only on the beta channel); while it answers, or when it cannot
  (offline, rate-limited), the window shows the appcast's notes of the offered version.
- **Help › Release Notes…** (and *All Release Notes…* in the update window) lists every published version,
  newest first, the running one marked *Installed*, with Reload; a version an appcast offers that GitHub
  does not list yet is added from the appcast.

The requests are plain anonymous GETs (no token, no cookie, User-Agent `AlphaReplica/<version>`, 15 s
timeout for the API). Notes render headings, lists and inline formatting; only `https` links without a
user or password stay clickable (`ReleaseNotesText`, AlphaShared's rule). A leading
`## AlphaReplica <version>` line is not repeated under the version's title. Write the notes for users:
what changed for them, a few bullets, no internal names, paths or hosts — they are public.
