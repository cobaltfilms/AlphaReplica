# AlphaReplica — product & architecture spec (draft v0.1, 2026-12-01)

Verified offload for set and post. Copy camera cards, sound cards, shuttle SSDs and
folders to local drives, SMB shares, LTO and any cloud or server (through rclone), prove
every byte arrived, and hand out a copy certificate and a picture report. Open-source
member of the Alpha suite.

UI proposal: `design/alphareplica-ui.html` (Offload window, report, Tape window).
Competitor notes (Hedge OffShoot / Canister / FoolCat, ShotPut Pro / Studio): `docs/`.

## 1. Positioning

| | Hedge | ShotPut | **AlphaReplica** |
|---|---|---|---|
| Offload | OffShoot (Std/Pro) | Pro / Studio | ✓ |
| Picture reports | FoolCat (separate app) | built in | ✓ built in |
| LTO | Canister (separate app, kexts + macFUSE) | none (sold separately) | ✓ built in |
| ASC MHL | Pro only, slowest mode only | ✓ | ✓ always, default |
| Default verification | size only | size + source hash | **full read-back** |
| Watch folders | AppleScript + EditReady | mount reactions only | ✓ native, drives *and* folders |
| SMB | "just a mounted disk" | idem | first-class: credentials, reconnect, throughput |
| Licence | paid, yearly updates | paid + update plan | open source |

The pitch is one app instead of three. Every copy is verifiable by default, and
the job journal survives a cable pull without breaking the MHL chain.

**Goal for Cobalt:** retire Hedge Canister on the archive Mac. Cockpit keeps its
tape catalogue, now fed by AlphaReplica.

## 2. UI principles (Hedge simplicity, Alpha chrome)

- **Cards are objects.** Sources on the left, destinations on the right, transfers in the
  middle. Drag a source onto destinations; drag a destination onto another to cascade.
  Click a card name to label it (auto-labels `A{counter}` à la OffShoot).
- **One primary button** in the top bar ("Start 2 transfers").
- **One verdict per card**: *Sealed* means every file was verified on every destination,
  and the MHL is written. Ejecting an unsealed card asks first.
- **Alpha console chrome**, the same as AlphaConsole/AlphaDCP:
  - 44 px top bar with workspace tabs (OFFLOAD · REPORTS · TAPE · HISTORY);
  - LED status strip;
  - 28 px uppercase panel headers with an accent underline;
  - 24 px status bar;
  - dark only, tabular mono numbers.
- **Accent: violet `#A48CFF`.** DCP owns cyan and SUB owns amber.
- **Destination-kind hues** reuse AlphaDCP's track hues: RAID blue, NAS teal, LTO orange,
  shuttle violet. Green, amber and red are reserved for verdicts.
- **Progress lanes:** red means hardware/IO failure and orange means checksum mismatch,
  never the same colour (from OffShoot).
- **No hidden prefs.** Everything Hedge hides behind `defaults write` gets a real control
  or is dropped.

## 3. Architecture

macOS 14+, Swift 5.10 tools, SwiftPM, SwiftUI + AppKit where needed. The project is
self-contained and does **not** depend on private AlphaShared. An open-source app must
build from a public clone, and AlphaShared lives on git.cobaltfilms.be. The console theme
tokens are copied into `ReplicaUI`. If AlphaShared's OSS mirror later exposes a UI
target, switch to it.

```
Sources/
  ReplicaCore/      model: Source, Destination, Job, FileRecord, Seal, Preset, Template tokens
  ReplicaHash/      xxHash (vendored C, BSD-2): xxh64, xxh3-64, xxh128; MD5/SHA1 (CryptoKit); C4
  ReplicaMHL/       ASC MHL v2 read/write/verify (chain, generations); legacy MHL v1 read
  ReplicaEngine/    copy engine, verification, journal (SQLite), scheduler, resume
  ReplicaVolumes/   DiskArbitration (mount/eject/identify card type), NetFS (SMB), FSEvents watch
  ReplicaMedia/     clip grouping (spanned clips), metadata (ffprobe/AVFoundation), thumbnails
  ReplicaReports/   certificate + picture report → PDF (CoreGraphics), HTML, CSV, JSON
  ReplicaTape/      LTFS driver layer, tape catalog, spanning planner, label printing
  ReplicaBridge/    catalog export + job inbox (generic) — Cockpit is one consumer
  ReplicaCloud/     cloud and server destinations through rclone (separate process): upload stage, accounts
  ReplicaUpdate/    automatic updates (the suite's updater, from AlphaShared, until it is public)
  ReplicaUI/        console theme, cards, lanes, panels
  AlphaReplica/     @main app
  replica/          CLI (same engine): `replica copy`, `replica verify`, `replica tapes --json`…
  ReplicaAgent/     LaunchAgent helper: watch rules keep working with the window closed
```

### 3.1 Copy engine
- **Read once, write many.** One reader per source streams large aligned buffers
  (`F_NOCACHE`, 8–64 MB adaptive) into N destination writers. The hash is computed on
  the read stream, so the source is never read twice unless asked.
- **Per-destination queues**, so a slow NAS never throttles the RAID. IO-aware scheduling
  avoids, for example, two jobs reading the same card at once.
- **Journal** in SQLite, per job and per file, with byte offsets. Resume continues a
  partial file and appends to the *same* MHL generation, unlike OffShoot (new log) and
  ShotPut (partial MHL).
- **Safety checks:**
  - files written to `.replica-partial` then renamed, with mtimes preserved;
  - illegal characters handled per destination filesystem (exFAT/SMB/LTFS percent-encoding);
  - 0-byte "broken media" detection;
  - file-count-changed-during-copy warning;
  - Codex/bundle completeness rules;
  - ignore rules by extension or bundle size.
- **Duplicate detection** on path + size + mtime, *or* by an existing source MHL hash.
  Existing ASC MHL hashes on a source are trusted when size and mtime match.

### 3.2 Verification modes
The source is always hashed while it is read for copying (one pass).

| Mode | What | Seal? |
|---|---|---|
| Size only | size check on destinations | no ("Copied") |
| **Read-back** (default) | read every destination back from the medium (`F_NOCACHE`) and compare hashes; a mismatch is copied again once ("healed") | **yes** |
| + Re-read source | independent toggle: hash the source a second time (flaky readers) | — |

Algorithms: **xxh128 default**. Add MD5/SHA1 when a lab asks, and xxh64 for legacy tools
(Canister MHLs and Cockpit's importer use xxhash64). Several can be on at once.

**Idle re-verification:** when a destination goes idle, re-verify its MHL. If it fails,
heal it from another destination (from OffShoot).

### 3.2b Failing cards (Paul, 2026-12-03)
A failing SD card (sound recorder, December 2026) gave copies that were wrong with no error anywhere:
it returned **different data for the same bytes** from one read to the next (28 % of its 1 MiB areas,
wrong 61 % of the time there), with a few 30 s timeouts. Reading the destinations back cannot see
that: they hold exactly what the card returned. Only reading the source again can.
- **Every read of the source** is tried again on error (5 attempts, growing pauses); in OFFLOAD a
  read slower than 5 s per buffer counts against the card. A read that never works stops the job.
- **Spot check** (on by default, `spotCheckSource`): after the copy, windows of every file are read
  again (the first 1 MiB plus random ones, 2 to 64 per file) and compared (xxh128).
- **Escalation:** at the slightest anomaly (retry, slow read, a window that differs) the whole card
  is hashed again. A file whose two reads differ fails on every destination (`sourceChanged`), its
  copies are set aside, and nothing from it is sealed: "no copy of this file can be trusted".
- **Verdict** (`SourceHealth`): good / suspect (worn: retries or slow reads, every file read the same
  twice; copies sealed, retire the card) / unreliable (failing: do not format or reuse it).
  On the certificate (red "FAILING CARD" or amber "WORN CARD" box under the verdict), in the job
  log, a notification, the CLI (`sourceHealth` in JSON; exit 3 when only the source is at fault).
- **Failing cards are remembered** (`failing-cards.json` in the settings folder) by the card's own
  CID when it sits in the Mac's SD slot (survives formatting), else by volume UUID and capacity.
  Inserted again, it is labelled "Failing card" / "Worn card" and a notification says not to record
  on it.
- **A card macOS cannot mount** (blank, foreign, or failing: this one timed out at insertion) is
  listed under "Unreadable" in OFFLOAD, with the warning not to format it if it holds rushes.
- Later (stage 3): a rescue copy. What the December card taught: it got **worse with every read**
  (later reads returned the next 16 KiB flash page's data, consistently, where the first reads were
  right), so the first copy is the most valuable, every read must be kept, and a majority vote can
  elect the wrong version. Assemble per 16 KiB page from all reads, and let the content arbitrate:
  PCM audio must be aligned on its frames and continuous across page joins (a Viterbi path over
  the candidates), video by its container's structure. Then repair what stays open (isolated bad
  samples).

### 3.3 Sources & destinations
- **Volumes:** cards are identified by structure (SxS/XDCAM, ARRI, RED, BRAW, Sony
  X-OCN, Canon, Codex VFS, Zoom/Sound Devices WAV) to suggest the label, media type and
  template.
- **SMB:**
  - mount via NetFS with credentials in the Keychain;
  - shows link speed and free space;
  - reconnects and resumes after a drop;
  - SMB-friendly write sizes, and `.DS_Store`/AppleDouble suppression.
- **Folders** and **collections** (several folders as one source).
- **Watch rules:**
  - Drive rule: volume name pattern / volume UUID / "any card of type X" → preset → auto-start.
  - Folder rule: FSEvents, plus a settle time so a file still growing is not copied.
  - New-files-only, using the MHL history.
  - Run by ReplicaAgent even when the app is closed.
  - The NAVETTE (shuttle SSD) case is this rule: plug in, copy new files to RAID + NAS,
    seal, eject, notify.
- **Notifications:** macOS, ntfy (self-hosted), Slack webhook, email via SMTP. None of
  them are paywalled.

### 3.3b Cloud and server destinations (Paul, 2026-12-02)
Any cloud or server rclone reaches (S3 and compatibles, Google Drive, OneDrive/SharePoint, Dropbox,
Box, Nextcloud/WebDAV, iCloud Drive, Proton Drive, Azure, SFTP/SSH, FTP/FTPS…) is a destination.
Details for operators: `docs/cloud.md`.
- **rclone, shipped inside the app** (MIT, `Contents/MacOS/rclone`, a separate process, never linked),
  at a version pinned with its SHA-256 (`scripts/fetch-rclone.sh`, from rclone's PGP-signed sums).
- **Cascade, in parallel.** Cloud destinations are out of the card's lockstep copy (a slow uplink
  would throttle the drives). Each one is sent from the first *sealed* drive copy, in its own queue
  beside the next offloads (N uploads at once, each sending several files at once): the card can be
  ejected as soon as the drives are sealed. A source linked only to clouds is hashed, then sent
  from itself.
- **Verification per destination.** *Read-back* (default): every file downloaded again and hashed;
  only then is an ASC MHL generation appended in the cloud folder, continuing the drive copy's
  history → **Sealed**. *Provider checksum*: the service's own hash (MD5/SHA-1/SHA-256,
  QuickXorHash, server-side md5sum over SFTP…) compared with the drive copy, no download →
  **Verified by the provider**, never sealed. No checksum on the service: read-back.
- Same rules as a drive: never replace a different file, heal once, resume from the journal (what
  was sent is read back, not re-sent), incremental by the cloud folder's MHL, certificate per upload.
- **Accounts** in AlphaReplica's own rclone config, encrypted with a random password in the login
  keychain, handed to rclone on stdin. Added from the app (forms for the usual services, any rclone
  backend under *Other service…*, rclone's own questions for browser sign-in and 2FA) or with
  `replica cloud add` / `replica cloud config`.

### 3.4 Presets & naming
- Presets are shareable JSON (`.replicapreset`) and install on double-click.
- **Folder/rename templates** use tokens such as `{project}` `{shootday}` `{date:yyMMdd}`
  `{media}` `{card}` `{camera}` `{counter}` `{contentDate}`, with a live preview.
- The shoot date rolls over at a configurable hour (night shoots).
- The shoot day (DAY04) is moved on by hand: one click on the DAY chip in OFFLOAD's top bar for the
  next day, Shift-click for the previous one. Cards already queued or copying keep their day.
- Custom fields (Project, DOP, DIT, Reel…) are asked once per day, not per card.

### 3.5 Reports
- **Copy certificate:**
  - sources, destinations and full paths, file counts, sizes, algorithms, verification
    mode, timings and throughput, skipped or ignored files with reasons;
  - the MHL generation and the **sha256 of the manifest**, plus a QR code to the MHL path.
  - Formats: PDF + CSV + JSON.
  - OFFLOAD also puts a copy of the PDF in each drive destination's shoot-day folder
    (`PEX/DAY04_261203/`, the template level with `{shootday}`, else `{date}`), beside the card
    folders and outside their MHL. Never replaces a file; an offline drive is skipped. Not yet in clouds.
- **Picture report:** the same PDF, appended.
  - N stills per clip (default 3; filmstrip up to 10; optional slate frame), decoded from
    the **destination** copy.
  - Per-clip metadata: TC in, duration/frames, codec, resolution and fps, lens and T-stop,
    ISO, WB, size and hash.
  - LUT or auto Rec.709 for log/RAW.
  - Anamorphic de-squeeze.
- **Day/wrap report:** multi-select jobs in HISTORY to get one document.
- **Metadata path:**
  - ffprobe + AVFoundation cover ProRes, H.264/HEVC, DNx, XAVC/MXF and WAV (BWF/iXML for
    sound reports).
  - RAW formats (R3D, ARRIRAW/MXF-ARRICORE, BRAW, X-OCN, Canon RAW) need vendor SDKs.
    These are free to use but not redistributable in a public repository, so they are
    **optional plugins** that the user installs or a build script fetches.
  - Sony clips: the camera's `…M01.XML` beside each clip gives timecode and camera settings
    for every Sony format; X-OCN pictures come from Sony RAW Viewer's `rawexporter`, run in
    place and never copied (docs/plugins.md › Sony).

### 3.5b ARRIRAW → HDE (optional step, ALEXA 35 / 35 Xtreme / 265)
Source: ARRI's *ARRIRAW HDE Transcoder Quick Guide 1.6.4*.
- **What HDE is:** CODEX High Density Encoding, a lossless compression for ARRIRAW, about
  40 % smaller. A decoded HDE frame is a bit-exact match for the original ARRIRAW.
  Everything is smaller downstream, and LTO is the big win: fewer tapes, roughly twice
  as fast to restore.
- **How we call it:** through ARRI's free `arrirawhde` CLI, **installed by the user and
  never bundled**. The EULA grants no redistribution. It is detected like the RAW plugins.
  - Accepted input is only "new style" MXF/ARRIRAW (RDD 54/55). The codec identifier
    `a` in the clip name becomes `h` (`…_a12NR.mxf` → `…_h12NR.mxf`).
  - The transcoder also patches the ALE file.
- **Pipeline:**
  1. Offload the ARRIRAW card as usual and seal it on the primary RAID. The original is
     safe before anything is transcoded.
  2. Run HDE **once** from the sealed RAID copy:
     `arrirawhde -c m2-xxh128 -r <report.json> -i <RAID/A_0001_12NR> -o <staging>`.
  3. AlphaReplica copies `<staging>` to the HDE destinations (NAS, LTO session, shuttle)
     with its normal engine: read-back, seal, certificate.
- **Why encode once:** every encode writes a new MXF Instance UID, so two runs give two
  different checksums for the same clip. Encoding once and fanning out with our engine
  keeps one hash per clip everywhere.
- **The ASC MHL chain breaks by design:** the HDE files are new files. The certificate
  records the link instead: ARRIRAW clip and hash → HDE clip and hash, plus the
  transcoder's JSON report.
- **QC gate:** ARRI recommends keeping the ARRIRAW until the HDE has passed QC. The UI
  never offers to delete the ARRIRAW originals until a human ticks "HDE QC passed".
  HDE files also carry an image CRC; validate it when ARRI's tools expose it.
- **The Codex Device Manager path also works:**
  - CDM presents ARRIRAW media as a virtual HDE volume, so AlphaReplica can offload from
    it like any source.
  - CDM's own guidance mentions a possible second read pass. We avoid it: our engine
    hashes while copying, in one read.
- **Check before shipping:** the EULA is "purpose restricted". Confirm that calling
  `arrirawhde` from a third-party app is allowed. The Quick Guide documents the CLI for
  exactly this kind of batch or job use.

### 3.6 LTO — replaces Canister
**Phase A: the LTFS reference implementation, through macFUSE.** AlphaReplica drives `ltfs`,
`mkltfs` and `ltfsck` and writes through the mount point.
- **AlphaReplica ships its own LTFS** (2026-12-07, so that Canister can go): IBM's open-source
  reference implementation (BSD-3, the code Canister ships too), 2.4.9.1, built by
  `scripts/build-ltfs.sh` from pinned sources checked by SHA-256, with its own ICU 79.1 (PGP-checked),
  for macOS 14+, in `Contents/Helpers/LTFS`. Two upstream bugs are patched in the script: the macOS
  plugin's install ignores DESTDIR, and `arch_open` creates write-only files (open PR ltfs#612).
  AlphaReplica writes its configuration (Application Support/AlphaReplica/LTFS/ltfs.conf, the
  plugins' real path) and passes it to every call. Only macFUSE remains to install. It falls back
  to an installed LTFS (Canister's 2.4.8.2, a vendor's) when its own is missing: Intel Macs for now
  (the build is Apple silicon only). Checked on the archive Mac: a file-backed tape formatted,
  written, remounted and compared, then read by Canister's LTFS; both LTO-8 drives listed and their
  tapes named; a write session on the scratch tape (see Speed).
- **Preflight panel:** drive visible (SAS/Thunderbolt), LTFS present, macFUSE present,
  firmware. Green/orange/red with fixes.
- **Format:** name = physical label, following Cobalt's rule (`ARCLTO8_117`, numbers
  under 100 written on three digits). Compression off. Discovery-compliant index.
- **Capacity:** realistic capacity with a 5 % index reserve (LTO-7 6 TB, LTO-8 12 TB,
  LTO-9 18 TB native).
- **Writing:**
  - files ordered folder-contiguous (no shoe-shining);
  - read-back verification by default;
  - ASC MHL and a catalogue index written *on the tape* as well.
- **Speed** (measured on the archive Mac, 2026-12-05: Mac mini M2, SAS adapter in a Thunderbolt
  enclosure, half-height LTO-8 drives whose own top speed is 306 MB/s):
  - a batch is written in one go, then read back in one pass and sealed (no rewind per item);
  - **the Mac is kept out of its idle power state while writing** (`FullSpeedHold`, Settings › Tape).
    While the GPU is idle, an Apple-silicon Mac lets the adapter fetch the data from its memory at
    about 180 MB/s only — whatever the block size, the compression, the source or the processor
    load — and the drive settles on a slow tape speed. While the GPU works, however little, the
    adapter fetches at about 265 MB/s. A tiny Metal task running during the write takes a session
    from 164 to 258 MB/s written. Found with the drive's own counters (IBM log page 37h) and raw
    SCSI writes; reading is not affected;
  - LTFS writes its own index every 30 minutes, not every 5 as LTFS and Canister do: each index
    stops the drive for about half a minute. The session writes the index itself once everything
    is written, before reading back (otherwise the drive winds to the end of the data and back in
    the middle of the read-back). A power cut costs at most 30 minutes of writing, redone on resume;
  - reading back runs at the drive's speed (290–300 MB/s).
  The same 80 GB session, written, read back and sealed: 20 min 15 s before, 13 min 46 s after.
- **Speed from a share** (2026-12-07, the archive's NAS over 10 GbE, a folder of 4,430 camera files
  of about 30 MB): the share answers each file after a round trip, so files read one after the
  other came at 277 MB/s (one big file: 800 MB/s), and the tape was written at 155–160 MB/s.
  - the next files are read ahead, four at once, while the current one is written
    (`FilePrefetcher`, up to 1 GB in memory, files up to 256 MB; bigger ones stream as before):
    the share then gives 715 MB/s and the tape is written at its own speed, 248 MB/s, most of the time;
  - the pieces of every file read again from the source once the write is done (the spot check)
    are read four files at once too: 25 s instead of 100 s for 5,926 files, about
    5 minutes saved for a film of 26,000 (the drive stands still meanwhile). From a card, one file
    after the other as before.
  The same 95 GB folder, written, read back and sealed: written at 130 MB/s on average before
  (155–160 while the data flowed), 173 MB/s after (248 while it flowed); 22 min 30 s before, 18 min after.
  What remains is the drive's: it slows down for about a minute now and then (LTFS waits on it), and
  the session's first minute (mount, scan of the share, positioning at the end of the data).
- **Spanning:** the planner never splits a *unit* (a film, a shoot day, a card folder;
  the user picks the unit) across tapes. Cockpit's knapsack rule (`archivage.ts`)
  becomes the default planner. Tape requests are shown before the session starts.
- **Catalogue:**
  - SQLite with every file, size, hash and mtime, searchable offline;
  - the **Canister importer** reads `Catalogs/` (empty-file trees) + `Media Hash Lists/*.mhl`,
    so day-one history is complete;
  - a NeoFinder importer is optional.
- **Restore:** select files in the catalogue, insert the requested tape, then verify
  against the stored hashes.
- **Labels:** barcode label and case-insert PDF. Brother QL printing (Cockpit already
  has `brotherQl.ts`).
- **Scheduling:** "tape session at 19:00" stages jobs from the primary RAID copy, so
  cards go back to camera early.

**Drive maintenance (TAPE › Drive › Maintenance, `replica drive`)** — what Canister's preflight
does, without depending on Hedge's services:

- **Inventory** from macOS's own SAS inventory (`system_profiler SPSASDataType`): vendor, model,
  firmware, adapter. It never opens the drive, so it is safe while a tape is mounted.
  The archive Mac (2026-12-01): two QUANTUM ULTRIUM-HH8 at S2T5 behind an ATTO ExpressSAS H1280 GT.
- **Firmware status** against AlphaReplica's own catalogue (`FirmwareCatalog`, built in, overridable
  by `Application Support/AlphaReplica/firmware.json`). Quantum HH SAS: LTO-9 T3Q1, LTO-8 S2T5,
  LTO-7 S2T5 (Quantum's page, 2026-12-01). IBM versions are not tracked yet (Fix Central needs an
  account). HPE firmware is vendor-locked and flashed with HPE L&TT on Windows or Linux.
- **Firmware update** through IBM ITDT's scripting mode (`itdt -f tape0 ucode <file.fmrz>`), which is
  what Hedge's documentation walks through by hand. It is refused unless all of these hold: ITDT is
  present, the file is a .fmrz for the drive's generation and SAS (not FC), the drive is not HPE,
  no LTFS mount or Canister is running, and the operator typed the drive model. The update is never
  killed half-way. **Not yet run on hardware** (both of the archive Mac's drives are already at the latest firmware).
- **Software**: macFUSE (installed, loaded, waiting for approval), LTFS installations and
  versions (AlphaReplica's own, Canister's 2.4.8.2 in `/usr/local/canister/bin`, the older 2.4.6.1 framework), ITDT;
  latest macFUSE and open-source LTFS releases from their GitHub projects. Installing macFUSE
  needs the operator (kernel extension approval, Reduced Security on Apple silicon, restart):
  AlphaReplica links the signed release and reports the state; it does not script the approval.

**Phase B (later): a native LTFS engine** (SCSI via IOKit, LTFS format written by us), so
the app no longer needs macFUSE or vendor LTFS. The reference LTFS
(github.com/LinearTapeFileSystem/ltfs) is the spec source. This is the real fix for
Canister's install pain, and big enough to stay out of v1. Tape libraries and
changers come after that.

### 3.7 Cockpit bridge (optional; off by default in the OSS build)
Today Cockpit reads Canister on the archive Mac over SSH, read-only:
- `Catalogs/` trees and `Media Hash Lists/*.mhl` (`canister.ts`, `canisterSync.ts`);
- loaded tapes via `open canister://gettapes?path=…; sleep 4; cat` (Cockpit's archive client).

The bridge replaces those with a documented, stable interface. It is generic and works
for any MAM; Cockpit is simply the first consumer.

1. **Catalog export (Replica → anyone):**
   - `~/Library/Application Support/AlphaReplica/Export/tapes/<TAPE>.jsonl`
     (one line per file: path, size, mtime, xxh64, xxh128);
   - `…/Export/mhl/` with the ASC MHL v2 files;
   - `replica tapes --json` gives loaded tapes and mount points synchronously, with no
     URL scheme and no `sleep`.
   - On the Cockpit side, `replicaSync.ts` sits next to `canisterSync.ts` and uses the same
     SSH read path. Historical Canister catalogues keep being read until they are
     imported.
2. **Compositions (Cockpit → Replica):**
   - Replica **pulls** from a Cockpit endpoint (e.g. `GET /api/archivage/compositions`,
     token in the Keychain) and shows each one as a pending tape session
     ("composition #41 · Alex").
   - Pulling keeps Cockpit's rule that it never writes on the archive Mac.
   - When the session is sealed, Replica reports back by POST (or Cockpit simply sees the
     new catalogue on its next sync).
3. Tape names are passed through untouched. Cockpit's `normaliserNumero` rule is applied
   at format time, so both sides agree.

## 4. Milestones

| | Scope | Done when |
|---|---|---|
| **M1 Engine** ✅ 2026-12-01 | ReplicaHash, ReplicaMHL, ReplicaEngine, CLI `replica copy/verify` | a card copies to 2 drives with full read-back, the ASC reference tool (`ascmhl create`, see `scripts/interop-ascmhl.sh`) re-verifies our MHL and agrees on every hash, and resume after a cable pull is proven by test |
| **M2 Offload app** ✅ 2026-12-01 | cards UI, presets/templates, certificate PDF, eject guard | a DIT offloads a day on set with the app alone |
| **M3 Automation** ✅ 2026-12-01 | watch drives/folders, ReplicaAgent, SMB first-class, notifications | NAVETTE plugged in → sealed on RAID + NAS → ntfy |
| **M4 LTO + bridge** ✅ 2026-12-01 (simulated); first real format + write + bridge report on the archive Mac's LTO-8 drives 2026-12-04 | LTFS phase A, catalogue, Canister importer, spanning, restore, labels, Cockpit bridge | **Canister switched off on the archive Mac** |
| **M5 Reports+** ✅ 2026-12-01 (RAW plugins pending) | picture report, ffprobe metadata, wrap report, RAW plugins | report parity with FoolCat |
| **M6 Cloud** ✅ 2026-12-02 (tested against rclone's local backend; to try on real accounts) | rclone shipped in the app, cloud destinations, parallel upload queue from the sealed copy, read-back seal / provider checksum, accounts, CLI `upload` / `cloud` | a card sealed on the RAID is sealed on Wasabi and Drive while the next card offloads |
| later | native LTFS, libraries, transcode proxies | |

Because retiring Canister is the business goal, M4 can be pulled ahead of M3/M5 if
the archive Mac matters more than the set.

## 4b. Workspaces (Paul, 2026-12-01)

OFFLOAD, COPY and TAPE are separate workspaces, plus HISTORY and AUTOMATION.

- **OFFLOAD** — shoot cards: day/media folder template, labels, eject guard, picture report.
- **COPY** — drives and folders copied as they are (`{card}` = their own name), incremental
  by default; shuttles and watch folders live here.
- **TAPE** — catalogue, plan, write, restore, Cockpit compositions.
- Destinations are shared; each workspace has its own sources, transfers and Start button.
- A working drive full of WAVs next to video is a drive (COPY), not a sound card.

## 4c. Projects, preferences, tape in OFFLOAD (Paul, 2026-12-03)

Not every use needs a project: only OFFLOAD has one.

- **Three layers, three kinds of files** in `~/Library/Application Support/AlphaReplica/`:
  - `preferences.json` — this Mac and its operator: notifications, menu bar, updates, cloud uploads,
    LTO drive/LTFS/Cockpit, report numbering, COPY's template and checksums, the operator who signs
    COPY and TAPE, the open project;
  - `destinations.json` — **one list shared by every workspace and project** (RAID, NAS, shuttles,
    clouds; tape later);
  - `Projects/<name>.arproj` — one per shoot (0.2.x's `<id>.json` files are renamed once): name, shoot day and night-shoot hour, DIT, camera letter and
    card counter, folder template, checksums, verification, certificate, picture report, eject, and
    **the destinations it uses, chosen by the project** from the shared list.
- **Project files** (Paul, 2026-12-03): `<name>.arproj`, JSON, renamed with the project ("HARBOUR 2"
  beside another HARBOUR); the id inside says which project it is. The file also carries a copy of the
  destinations the project uses (never a password), read only when it is opened on another Mac: there
  each one is matched by id, else by folder (or cloud folder), else added. Double-click a .arproj or
  File › Open Project…: one of this Mac's opens; one from elsewhere is added to the projects; the same
  project saved differently asks *Replace* or *Keep Both* (a second project, same name, same folders).
  File › Export Project… writes a copy anywhere. One window (`Window`, not `WindowGroup`, which opened
  a window per file).
- **Two kinds of settings** (Paul, 2026-12-03): OFFLOAD's right-hand pane, tab *Project*, holds the
  open project's (name, day, DIT, card numbering, night-shoot hour, template, checksums, verification,
  certificate, picture report, eject, its file); COPY's pane its own (template, checksums,
  verification, certificate). *AlphaReplica › Settings… (⌘,)* holds this Mac's: General (operator
  who signs COPY and TAPE, projects and reports folders, menu bar, open at login), Notifications,
  Cloud, Media Tools, Tape, Updates — nothing there changes how a project's cards are copied or named.
- **OFFLOAD** has a project menu (switch, its settings, new — empty or like the open one, open a file,
  Show in Finder, export).
  Another project cannot be opened while cards are being copied for this one; cards waiting are
  relinked to the new project's destinations. Each transfer keeps the project and preset it started
  with (certificate, history, eject). Removing a destination in OFFLOAD removes it from the project;
  in COPY it forgets it everywhere.
- **COPY and TAPE** show no project. COPY's settings are preferences. History records the project
  of shoot cards only and filters by project or COPY.
- **Migration**: a `settings.json` from before is split once into the three files (its project
  becomes the first one, offloading to every destination; rules stay in the preferences), then kept
  as `settings.before-projects.json` — without any SMB password, which goes to the keychain. An
  older AlphaReplica opened afterwards finds no settings.json and starts empty; the new files are
  untouched by it.
- **Still to do, in this order**: (2) ~~a Settings window (⌘,)~~ (done 2026-12-03), export/import of a single
  `.alphareplica` file (no passwords; cloud accounts by name or encrypted with a chosen password),
  import with a preview of what changes, dated automatic backups (last 30) with "Revert to…", and
  the origin of each setting shown ("Project X" / "Preferences"); (3) automation split: card rules
  into OFFLOAD › Automation (per project), drive and folder watch rules into COPY › Watch;
  (4) **tape as an OFFLOAD destination, fed from the sealed drive copy in an automatic queue**
  (never in parallel from the card: tape speed, shoe-shining, rewinds for read-back would hold the
  card), after each card or in a session (an hour, or an amount waiting); a card is never split
  across tapes, a full tape asks for the next one; the catalogue is fed as for any archive; a card
  sent only to tape is hashed first, then written from itself. No copy of the project file is
  written with the rushes (Paul, 2026-12-03).

## 5. Decisions (Paul, 2026-12-01)
1. **Licence: GPL-3.0.** Vendored xxHash (BSD-2) and reference LTFS (BSD-3) are compatible.
2. ~~No AlphaShared dependency~~ — superseded 2026-12-01: AlphaShared and every Alpha suite app
   are now open source, so AlphaReplica may depend on AlphaShared (updater, bug reports, UI chrome)
   like AlphaSUB and AlphaDCP do.
3. **Bridge: Replica pulls** compositions from Cockpit; Cockpit stays read-only on the archive Mac.
4. **Accent: violet `#A48CFF`.**
5. **RAW decoding = optional plugins** around vendor SDKs, never committed to the repo.
6. macOS floor 14, like the suite.
7. **Clouds through rclone, shipped inside the .app** (Paul, 2026-12-02), not downloaded on first use
   nor left to the operator: about 90 MB per architecture.
8. **Cloud verification: read-back by default** (Paul, 2026-12-02); the provider's checksum is a choice
   per destination and gives "verified by the provider", never "sealed".
9. **Automatic updates** (Paul, 2026-12-02) with the suite's updater: AlphaShared's, copied into
   `ReplicaUpdate` while AlphaShared is private (a public clone must build), feed on this repository.

## To do

- **Cloud on real accounts**: everything is tested through rclone's local backend; run a card to Wasabi
  (or another S3), Google Drive (own OAuth client) and an SFTP server before relying on it on set.
  Watch Google's 750 GB/day upload cap and OneDrive's 250 GB file limit.
- **Two uploads to one OAuth account at once** (Drive, OneDrive, Box): each rclone process may refresh the
  token and rewrite the accounts file. Check that rclone keeps it consistent (Box refresh tokens are
  single-use); if not, run uploads to the same OAuth account one after the other.
- **HDE folders** (Create HDE) are copied to the other drives but not yet to the cloud destinations.
- **Automatic updates** ✅ 2026-12-02 (Paul): AlphaShared's reviewed updater (public GitHub feed, no token,
  Developer ID + team + notarization + version gate) with AlphaNote's install-location fix, kept in
  `Sources/ReplicaUpdate` until AlphaShared is public (then: depend on the package, same appcast format).
  Never installs while copies, uploads or tape run. Releases: `scripts/release.sh`, see docs/releasing.md.
  First release with it: 0.2.0 (not published yet).
- **Bug reports through AlphaShared**: still to adopt once they have a destination that does not need the
  retired licence server and AlphaShared is public. Besides the update check (which can be turned off),
  AlphaReplica makes no network call of its own beyond the ones the operator configures (Cockpit, ntfy,
  webhook, SMB, clouds).
