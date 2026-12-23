# CLAUDE.md

AlphaReplica — verified offload (OFFLOAD), plain verified copies (COPY), LTO archive (TAPE)
for the Alpha suite. macOS 14+, SwiftPM, **GPL-3.0**, open source like the whole suite
(Paul, 2026-12-01). Published 2026-12-01 at github.com/cobaltfilms/AlphaReplica (remote `github`,
public, history starts at the open-source release); `origin` is git.cobaltfilms.be/paul/AlphaReplica (private),
which also keeps the earlier history in `archive/before-publication`. Push `main` to both.

Read `SPEC.md` (product, decisions, milestones) and `README.md` (layout, commands) first.

## Commands

```bash
scripts/fetch-rclone.sh --native        # pinned rclone into build/rclone (cloud tests, swift run)
scripts/build-ltfs.sh                   # AlphaReplica's own LTFS + ICU into build/ltfs (make-app.sh ships it)
swift build
swift test                              # run serially; media tests need ffmpeg, cloud tests rclone
.build/debug/AlphaReplica --selftest    # drives the real app model end to end
AlphaReplica.app/Contents/MacOS/AlphaReplica --live-check  # FIND & RESTORE against Settings' Cockpit, no window (start it with `open`, so the keychain answers)
.build/debug/AlphaReplica --snapshot out.png [--copy|--sync [--middle 0-2]|--tape|--history|--automation] [--pane 1]
.build/debug/AlphaReplica --snapshot-settings out.png [--tab general|notifications|cloud|media|tape|updates] [--height N]
.build/debug/AlphaReplica --snapshot-update out.png | --snapshot-release-notes out.png [--beta] [--offline]
.build/debug/AlphaReplica --snapshot-report out.png [--failed] [--long]   # Help › Report a Problem…, sends nothing
scripts/interop-ascmhl.sh               # cross-check MHLs with the ASC reference tool (needs uv)
scripts/make-app.sh [--native]          # build/AlphaReplica.app — never while the app is running
scripts/release.sh <version> --notes f.md  # release for the updater (local; --publish is Paul's call)
```

## Rules learnt the hard way

- **Never rebuild `build/AlphaReplica.app` while it runs** (check `ps`); Paul copies real cards with it.
- **Only run a binary after a successful build**: a failed build once launched the old app on Paul's screen.
- **Self-tests and tests write only to temporary folders** (journal, reports, settings).
- **Settings must decode old files**: every new field gets a default in `init(from:)`; a file that
  cannot be read is set aside, never overwritten.
- **The archive Mac is production** (host and login in `CLAUDE.local.md`, kept out of git): Canister mounts LTO there. Read-only by default;
  never open a drive another program has mounted (`LTFSDriver.busy`), never flash firmware or write
  a tape without Paul. Test binaries go to `~/AlphaReplica-test/`.
- **No secrets in sources or history** (the suite is public).
- Vendor SDKs / tools (RAW SDKs, ARRI `arrirawhde`, `art-cmd`, IBM ITDT) are never committed or
  linked; they are separate processes (see docs/plugins.md).
- rclone (clouds, docs/cloud.md) ships inside the app but is never committed: `scripts/fetch-rclone.sh`
  downloads the pinned version and checks its SHA-256. Cloud tests and the self-test use rclone's local
  backend and a throwaway config: they never touch the real accounts file or the keychain item `rclone-config`.
- Competitor manuals in `docs/*.pdf` are copyrighted and git-ignored.

- **Updates** (docs/releasing.md): `appcast.json` on GitHub `main` is live for every copy as soon as it is
  pushed: push it only after the release zip downloads (release.sh does it in that order). The
  updater code in `Sources/ReplicaUpdate` mirrors AlphaShared's; fix both together.
- **Report a Problem** (`Sources/ReplicaFeedback`): every POST to the feedback relay opens a **public** GitHub
  issue. Tests use a stand-in transport (the real one refuses under XCTest); never curl the relay to "check".
  Diagnostics stay app version + macOS + processor: no logs, volume or card names, paths, projects.
- **Discord** (docs/releasing.md): `release.sh --publish` (or `--discord-draft`) only writes
  `build/discord-<version>.md`; posting it with `scripts/announce-discord.sh` (AlphaSUB's channel, Keychain item
  `alphasub-discord-webhook`) is Paul's call each release. Never post, never read the webhook from the
  Keychain or print it; `--dry-run` needs neither.

- **Batches** (docs/scripting.md): scripts read the JSON of `replica batch`; keys, states and exit codes are only
  ever added. `Batch.schema` and the reader are kept the same (a test compares them).

## Dependencies

Zero external packages so far (xxHash vendored). AlphaShared may now be used (open source) — planned
for the updater and bug reports; see SPEC.md › To do for what must happen first.
