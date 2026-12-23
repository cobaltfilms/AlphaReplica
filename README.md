# AlphaReplica

Verified offload for set and post, part of the Alpha suite (AlphaSUB, AlphaDCP).
Copy cards, shuttle drives and folders to local drives, SMB shares, LTO and any
cloud or server (S3, Google Drive, OneDrive, Dropbox, Nextcloud, SFTP, FTP, iCloud
Drive… through rclone); read every copy back; seal it with an ASC MHL; hand out a
copy certificate and a picture report. GPL-3.0.

- Product & architecture: [`SPEC.md`](SPEC.md)
- Interface proposal: [`design/alphareplica-ui.html`](design/alphareplica-ui.html)
- Competitor manuals (Hedge, ShotPut, ARRI HDE): `docs/` (not redistributed)

## Status

- **M1 engine** — done: hashing, ASC MHL v2, copy engine, journal/resume, CLI. Since 2026-12-10 a
  destination step that fails for a moment (a share dropping its session) is tried again, a copy that
  is not sealed offers **Try again** (only what failed is copied and read back), and image sequences
  are recognised as one clip ([docs/image-sequences.md](docs/image-sequences.md)).
- **M2 offload app** — done: OFFLOAD (shoot cards), card detection, folder templates,
  copy certificate (PDF/CSV/JSON), eject guard, HISTORY.
- **M3 automation** — done: COPY (drives and folders as they are), watch rules for drives
  and folders, incremental shuttle copies, SMB shares mounted and remounted by the app,
  ntfy / webhook notifications, menu-bar mode.
- **Scripting** — `replica batch`: a script or an AI agent describes copies in a JSON file; they appear
  in COPY, checked and ready, and the operator (Start) or the script (`replica batch start`) runs them
  ([docs/scripting.md](docs/scripting.md)).
- **Two-way copy** — `replica sync`: two libraries completed from each other, files and folders named
  or placed differently recognised instead of copied twice ([docs/sync.md](docs/sync.md)). SYNC
  workspace: plan to review line by line, filters, schedules, archive of what is replaced or removed.
- **M4 tape** — done; first real run on 2026-12-04 (LTO-8, two drives: format, write with
  read-back, report to a planner). TAPE workspace, drive picker, Format / Erase (Discovery and
  Netflix options, as Canister), catalogue,
  Canister import, planner (films never split), LTFS write with read-back, restore verified
  against the catalogue, case-insert labels, catalogue export, Cockpit bridge (AlphaReplica
  side; Cockpit endpoints still to write, see docs/bridge.md). Since 2026-12-07 TAPE is laid
  out like OFFLOAD: films and Cockpit's compositions on the left (TO ARCHIVE · FIND & RESTORE),
  one job per drive in the middle (lanes, seal, speed chart on request, log), a card per drive
  on the right (Mount read-only · Unmount · Eject · Label · Check / Format / Erase) and the
  CATALOGUE; both drives write at once: *One drive*, *Spread* (whole films split across the
  tapes) or *Duplicate* (every film on two tapes, archived once sealed on both). A restore waits
  for its tape and ejects it after; a write never ejects. Tape settings, maintenance (firmware,
  macFUSE, LTFS) and the Canister import are in Preferences › Tape.
- **M5 picture report** — done: ffprobe/ffmpeg or AVFoundation for ProRes, H.264, HEVC,
  DNx, XAVC/MXF…; RAW through separate programs (never linked, GPL-safe), see
  [docs/plugins.md](docs/plugins.md): REDline adapter (R3D), ARRI Reference Tool adapter
  (ARRIRAW/HDE/ARRICORE), Blackmagic RAW plugin source (`Plugins/braw`, MIT, build with the
  SDK), plugin protocol for anything else. Camera metadata (EI, WB, lens, shutter) in the report.
- **M6 cloud** — done, tested through rclone's local backend: cloud and server destinations
  (see [docs/cloud.md](docs/cloud.md)), sent from the sealed drive copy in a queue beside the
  offloads, several at once; read back and sealed with an MHL in the cloud, or verified with
  the provider's checksum; accounts in an encrypted rclone config (password in the keychain).
- **Failing cards** — a card that returns different data for the same bytes is caught (pieces of
  every file read again; at the first doubt, the whole card): nothing from it is sealed, the
  certificate and a notification say not to reuse it, and the card is remembered (by its SD CID
  when it sits in the Mac's slot) and named if it comes back. A card macOS cannot mount is listed
  as unreadable. See SPEC.md §3.2b.
- **Automatic updates** — from this repository's releases, read anonymously; installed only if signed
  by the same Developer ID team, notarized and newer, never while copies run
  ([docs/releasing.md](docs/releasing.md)). The update window shows the notes of every version since
  the running one; *Help › Release Notes…* lists them all.
- **ARRIRAW → HDE** — with "Offload ARRIRAW as HDE" (project), an ALEXA 35/265 card is offloaded as
  HDE: ARRI's `arrirawhde` (installed by the user) reads the card once and writes the HDE to every
  destination at the same time; each is read back against the transcoder's checksums and sealed.
  The destinations never hold the ARRIRAW (about 40 % less space). "Create HDE" on a card already
  sealed as ARRIRAW adds its HDE beside it.

## Build & test

```bash
scripts/fetch-rclone.sh --native  # rclone at the pinned version, checked (cloud tests and `swift run` use it)
scripts/build-ltfs.sh           # AlphaReplica's own LTFS + ICU from pinned, checked sources → build/ltfs
swift build
swift test                      # run serially; media tests need ffmpeg, cloud tests rclone
scripts/interop-ascmhl.sh       # cross-check with the ASC reference tool (needs uv)
swift run AlphaReplica          # the app (or scripts/make-app.sh → build/AlphaReplica.app)
scripts/make-app.sh             # signed with your Developer ID (hardened runtime) or ad hoc, with a warning; ships rclone and LTFS
NOTARIZE=1 scripts/make-app.sh  # notarize, staple, zip + SHA-256
scripts/release.sh 0.2.0 --notes notes.md   # a release the updater offers (local; --publish to publish)
scripts/announce-discord.sh 0.2.0 [--dry-run]   # post build/discord-0.2.0.md (release.sh writes it), after asking
.build/debug/AlphaReplica --selftest              # drives the real app model end to end
.build/debug/AlphaReplica --snapshot out.png      # renders the window with demo data (--pane 1: project settings; --failed: a copy not sealed, with Try again)
.build/debug/AlphaReplica --snapshot-settings out.png --tab tape [--height 760]   # one tab of Settings (⌘,)
.build/debug/AlphaReplica --snapshot out.png --tape [--tape-demo spread|duplicate|restore|browse|search] [--writing] [--pane 1] [--left 1]
                                                  # TAPE: two drives at work (or browse/search: FIND & RESTORE); --pane 1 CATALOGUE, --left 1 FIND & RESTORE
.build/debug/AlphaReplica --snapshot-tape-states out.png   # one drive card per state (free, mounted, writing, asked, held…)
.build/debug/AlphaReplica --snapshot-tape-drive out.png [--erase]   # DRIVES and the Format / Erase sheet
.build/debug/AlphaReplica --snapshot-tape-same-name out.png [--refused|--comparing] [--next out2.png]   # a folder of the same name as a listed one: Cancel / Rename / Merge
.build/debug/AlphaReplica --snapshot-update out.png [--beta] [--offline]          # the update window, three versions skipped
.build/debug/AlphaReplica --snapshot-release-notes out.png [--beta] [--offline]   # Help › Release Notes…
.build/debug/AlphaReplica --snapshot-report out.png [--failed] [--long]   # Help › Report a Problem… (nothing is sent)
```

Zero external package dependencies. xxHash 0.8.3 is vendored (BSD-2). rclone 1.76.0 (MIT) is
shipped inside the app as a separate program, fetched and checked by `scripts/fetch-rclone.sh`;
its licence is in `Resources/ThirdParty/`. LTFS 2.4.9.1 (BSD-3, IBM's reference implementation)
and ICU 79.1 (Unicode licence) are built by `scripts/build-ltfs.sh` (needs Homebrew's autoconf,
automake, libtool and pkgconf, and macFUSE's headers) and shipped in `Contents/Helpers/LTFS`, Apple
silicon only for now; tapes need macFUSE installed.

## CLI

```bash
replica copy /Volumes/A012_SXS /Volumes/RAID/PEX/DAY04 /Volumes/NAS/PEX/DAY04 --hash xxh128,md5
replica resume <job-id>          # after a cable pull, ^C or crash; or to try a failed copy again
replica jobs
replica verify /Volumes/RAID/PEX/DAY04/A012_SXS
replica hash clip.mov --hash xxh64,xxh128
replica copy … --certificate ~/Reports --project "Projet Exemple" --author "A. Dupont" --pictures
replica copy /Volumes/NAVETTE_03 /Volumes/RAID --incremental   # shuttle: only what is not sealed yet
replica tapes [--loaded]                                        # LTFS drives, who holds each, preflight; --loaded names each loaded tape (read-only mount), never loads one
replica tape probe --drive 1 | --all                            # TEST UNIT READY only: rc, SCSI status, sense, state, ms (never mounts or loads)
replica tape format --name ARCLTO8_118 --drive 1                # LTFS format, recorded in the catalogue with its date
replica tapes --simulated ~/SimLibrary --drives 2 --loaded      # the tape commands on a simulated library (no drive; its own catalogue)
replica tape write /Volumes/RAID/PEX --tape TAPE_001 --drive 0   # archive to the loaded tape: write, read back, seal; prints both speeds
replica tape write /Volumes/RAID/PEX --tape TAPE_002 --drive 0 --tape TAPE_003 --drive 1 --duplicate   # the same folders on two tapes at once
replica tape write /RAID/FILM_A/RUSHES /RAID/FILM_B/RUSHES --as FILM_B_RUSHES --tape TAPE_001   # a second folder of one name, renamed on the tape
replica tape write /RAID/FILM_A/RUSHES /RAID/FILM_B/RUSHES --merge --tape TAPE_001   # both as one item (refused if a file differs)
replica tape eject --drive 1 [--tape TAPE_003]                  # only an unmounted tape in an idle drive (LTFS: its eject option)
replica tape load --drive 1 [--tape TAPE_003]                   # load again a cartridge ejected into the drive's mouth
replica tape index --drive 1 [--hash]                           # a tape written elsewhere, into the catalogue (read-only) so it can be restored
replica catalog import-canister "<Canister data folder>" --pad 3
REPLICA_COCKPIT_TOKEN=… replica catalog import-cockpit --url https://cockpit.example   # Cockpit's LTO catalogue (docs/bridge.md § 1b)
replica catalog index                                           # the search index beside the catalogue (the app keeps it up to date)
replica catalog search A009C014
replica catalog export ~/Library/Application\ Support/AlphaReplica/Export
replica cloud add wasabi-cobalt wasabi endpoint=s3.eu-central-2.wasabisys.com   # keys asked without echo
replica copy /Volumes/A012_SXS /Volumes/RAID/PEX/DAY04 --cloud wasabi-cobalt:rushes/PEX/DAY04
replica batch add day04.json [--start]                          # several copies prepared in the app from a JSON file, for scripts and AI agents (docs/scripting.md)
replica sync /Volumes/LIBRARY /Volumes/BACKUP --report ~/plan.tsv   # what each side misses, names written differently recognised; writes nothing without --apply (docs/sync.md)
replica upload /Volumes/RAID/PEX/DAY04/A012_SXS gdrive:Rushes/PEX/DAY04 --transfers 8 --provider-check
replica cloud config                                            # rclone's own setup, on AlphaReplica's accounts
```

`copy` reads the source once and writes every destination in parallel, reads
each destination back from the medium, copies a mismatching file again once,
and seals a destination only when every file matched. A card that carries its
own `ascmhl/` history is checked against it and the history is continued at the
destination. Existing different files are never overwritten: a file already on a
destination is copied again only if this job wrote it, or to repair a damaged copy
of the very file that destination's own MHL sealed; anything else is a conflict and
the destination is not sealed. A copy that still fails verification is set aside as
`<name>.replica-partial` (its bytes kept), so the next Start copies it afresh. A
file missing from a destination is copied even if that destination's MHL recorded
another file under the same name, but the destination is then not sealed (its
history would have to say "failed"); the message says which generation and how to
start a new folder or history. Names a destination cannot keep apart (`A001.MOV`
beside `a001.mov` on a case-insensitive volume, the same accented name in two
Unicode forms) are refused before anything is written.

## Layout

| Target | Holds |
|---|---|
| `CXXHash` | vendored xxHash (C) |
| `ReplicaHash` | xxh64 / xxh3 / xxh128 / MD5 / SHA1 / C4, streaming and multi-algorithm |
| `ReplicaMHL` | ASC MHL v2 read/write, history + chain, directory hashes, verifier |
| `ReplicaEngine` | copy engine, read-back, heal, seal, SQLite job journal |
| `ReplicaKit` | card detection, folder templates, auto labels, presets |
| `ReplicaBatch` | batches of copies a script prepares in the app: JSON manifest and schema, check against the disks, the folder where the CLI and the app meet |
| `ReplicaSync` | two folders kept the same: names compared, plan, moves and verified copies, last known state, archive, filters, schedules, saved syncs |
| `ReplicaReports` | copy certificate + picture report: PDF, CSV, JSON; tape labels |
| `ReplicaMedia` | clip metadata and stills (ffprobe/ffmpeg when installed, AVFoundation otherwise) |
| `ReplicaTape` | tape catalogue, Canister import, planner, LTFS / simulated drivers, sessions, restore, reading a tape into the catalogue |
| `ReplicaCockpit` | Cockpit, Cobalt's planner (optional): compositions and their reports, its catalogue imported; the app shows none of it until a Cockpit address is set |
| `ReplicaUpdate` | automatic updates: feed, signature / notarization / version checks, install helper (the suite's updater) |
| `ReplicaFeedback` | Help › Report a Problem…: the request to the suite's feedback relay and the reading of its answer (public GitHub issue) |
| `ReplicaCloud` | cloud and server destinations through rclone: upload stage (read-back, heal, MHL seal in the cloud), encrypted accounts |
| `AlphaReplica` | the macOS app (`Sources/AlphaReplicaApp`) |
| `replica` | command-line tool |
