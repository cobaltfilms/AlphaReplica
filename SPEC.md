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
  ReplicaFeedback/  Help › Report a Problem…: client of the suite's feedback relay (public GitHub issues)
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
- **Several copies at once, measured** (Paul, 2026-12-09: seven old drives to a NAS over 10 GbE, one
  at a time used a tenth of the link). Preferences › General › *Copies at the same time*: Automatic
  (default), one after the other (the old rule), or 2–8. Automatic: before a batch, `SpeedProbe` writes to
  each destination nobody is writing to (one stream, then four, ~2.5 s each, flushed, random bytes;
  hidden `.replica-speedtest-*` files at the volume's root when writable, else in the folder, removed at
  once and at the next probe; measured again after 30 min) and, when there is a choice, reads each
  queued source for 2 s (uncached). `ParallelPlanner` then starts copies in queue order: never two
  from one device (whole disk, or server for a share); a destination markedly slower with four writers
  than with one (under 85 %: a single hard drive), or not measured, gets one copy at a time; any other
  gets another copy while the copies to it leave room for half of the new one's expected rate (min of
  its source and the destination's one-stream speed). Running copies count at their measured speed
  (a copy reading back counts half); when every copy to a destination reads as fast as its source, the
  destination is not the limit and its capacity is raised to 1.5× what they send. At most 8. Re-planned
  when a copy ends, reaches read-back, or is queued, when the setting changes, and every 15 s while
  copies wait. The speed check is shown above the transfers. (0.3.1 required four writers to be 15 %
  faster than one: a NAS at 303/316 MB/s with seven ~100 MB/s drives then ran one at a time.)
- **Then adjusted from what the copies do** (`ConcurrencyTuner`, Paul, 2026-12-09): 2.5 s of writing
  measure a server's memory, not its disks — a Mac mini sharing a LaCie 5big (Thunderbolt 2) over SMB
  took 316 MB/s in the probe, then 145 MB/s on average with seven copies, 94 with one. Automatic starts
  at two copies; each number gets 30 s to settle, then 90 s averaged (copied + read back, every copy
  together), kept 30 min. One more while it was faster than one fewer by 5 % and copies wait; one fewer
  when a smaller number measured faster by 5 % — the copy started last that is still copying goes back
  in the queue (it resumes from the journal, as Resume does; never one reading back) and that number is
  not tried again for 30 min; a number a fifth slower than at its last measure means the server changed:
  the measures are forgotten and copies come down one at a time while it helps. The planner's rules
  (one reader per device, a single drive one writer at a time, capacity) still apply; the measures show
  above the transfers.
- **One speed chart per tab** (OFFLOAD, COPY), for every copy running at once together — the TAPE
  session chart: copied (violet) and read back (green), averages dashed, a tick per copy starting, the
  destinations' measured capacity dotted; a batch starts when a copy starts with none running; hidden
  or shown with one button (remembered).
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
- **Image sequences** (Paul, 2026-12-08): thousands of frames of 5–50 MB, each smaller than a buffer,
  so nothing overlapped inside a frame. 600 frames of 12 MB (7 GB) to two destinations on one SSD
  took 15–20 s to copy where one 7 GB file took 5–9 s. Two changes, both in OFFLOAD, COPY and `replica copy`:
  - **the next files are read ahead** while one is written (`CopyOptions.readAhead(from:)`, the
    `FilePrefetcher` of tape): from a share (smbfs, nfs, afpfs, webdav) four at once; from a card or a
    drive one, only ahead of the copy and never while the copy streams a bigger file itself (256 MB,
    files up to 64 MB); from a tape (FUSE) none. Nothing an incremental job keeps as sealed is read ahead;
  - **files are finished behind, in groups** (`FileFinisher`, one thread per destination): up to 16,
    or what has waited 0.5 s, are each handed to the drive (`fsync`), then one `F_FULLFSYNC` per device
    covers them, then each is renamed from `.replica-partial` and dated, in order. A flush to the medium
    empties the whole drive's cache and holds every write to it: one per frame, even behind, still cost
    6–9 s of the 7 GB. A file under its final name is still on the medium; the journal records it as
    written only then; `F_FULLFSYNC` falls back to `fsync` only where it is not supported (an EIO is a
    failure). Size-only jobs never resume from a partial (nothing reads it back). Tape keeps its own
    rule (flushed together before read-back).
  The same copy: 8.7–13 s instead of 15–20 s (12–16.5 s instead of 18–23.6 s with read-back). Reviewed
  independently (Fable, 2026-12-08: no deadlock, leak or data loss; its findings fixed before release).
  Both are decided by the files' size, never by their extension. Which formats are image sequences,
  and how a sequence is recognised and shown as one clip, is in docs/image-sequences.md
  (`ImageSequences`, 2026-12-10).
- **A destination that fails for a moment** (Paul, 2026-12-10). Seven drives copied to a share in one
  night: the server closed the SMB session 56 times in 26 hours (up to 28 times an hour with seven
  copies at once, none with one), the client reconnected each time, and the write under way at that
  moment failed with `EAGAIN` (35) or `EIO` (5). Until 0.4.0 one such error failed the file: 7 big
  files failed that night and three of the drives ended not sealed. Since then:
  - **every step on a destination is tried again** (`DestinationRetry`: create, write, flush, rename
    and dates, read-back): `CopyOptions.writeAttempts` = 6 tries, after 2, 4, 6, 8, 10 s (30 s in all).
    A write goes on from the byte it had reached, the file opened afresh by its name
    (`FileIO.reopenWrite`); the source is not read again. What waiting cannot mend fails at once
    (`DestinationRetry.hopeless`: no space, quota, read-only, permission, name too long, no such
    file…). A destination that used up its tries is tried once a step from then on, until a step
    works again: an unplugged drive does not cost 30 s a file. Each recovery is a line of the log
    (« Destination 1: writing … at byte … worked at attempt 2, after: … »); the error of a file that
    still fails says how many tries were made and gives the first error;
  - **a copy with a file that failed is `failed` in the journal**, not `finished`, and the read-back
    of each file is remembered (`verified`: job, path, destination, size, date, checksum; forgotten
    once the destination is sealed, or when the file is written again);
  - **Try again** on a copy that is not sealed (button on the transfer; `replica resume <job-id>`)
    runs the same job: what is sealed or written is not read from the source again, only the files
    that failed are copied, and only what was not read back, or changed since, is read back. The log
    says how many files were not read back again. After the app was quit, **Start on the same source
    and destinations goes on from the unfinished or failed copy** in the journal
    (`Journal.unfinishedJob`) instead of starting a new one, and says so in the log. Only when that
    copy is the last one between them (a copy done again since is not gone back on) and the source
    still holds what it copied: 64 of the recorded files, spread over the list, each with the size
    and date it had (another card under the same name starts a new copy). And a job run again takes
    a file's checksums from the journal only while the source file has the size and the date recorded
    with them (`CopyEngine.asRecorded`; size alone until 0.4.0): a file changed since is read and
    copied again;
  - **slow finishing is said** (`FileFinisher.takeSlow`): when giving each file its name and dates
    takes 0.75 s on average over 12 files, the log says so once per destination. Met on a share: a
    Finder window showing the folder being filled listed its 20,000 entries again at every file, 1.9 s
    a file, 6 MB/s on 10 GbE; 61 MB/s with the window closed.
  Limits: a copy run by 0.4.0 or earlier has no read-back records and is `finished` in the journal even
  when files failed, so Start on it again reads the source and reads back everything once (the files
  already there are kept, the failed ones copied); with two destinations of which one sealed, Try
  again still reads that one back and adds a generation to its history, as Resume always did. Not
  reproduced on a real share yet: the tests make each step fail through `CopyTestHooks`.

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
  - reconnects and resumes after a drop: a step that fails while the session comes back is tried
    again for 30 s (§ 3.1, *A destination that fails for a moment*); a share that stays away fails
    the copy, which Try again resumes;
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
- **Offload as HDE** (project option "Offload ARRIRAW as HDE", Paul 2026-12-09: the point of
  HDE is the space it saves, so the destinations get the HDE *instead of* the ARRIRAW,
  every destination, clouds included). `HDEOffloadEngine`:
  1. `arrirawhde -c m2-<first checksum> -r <report> -i <card folder> -o <dest 1> -o <dest 2> …`
     for each folder of the card that holds clips: the card is read once and every
     destination is written in the same pass, with identical bytes (measured with 1.6.4:
     same checksums on every output). The card's other files are copied by AlphaReplica.
  2. Each destination is written as `<card>.replica-partial` and takes the card's name only
     once sealed; a stopped encode starts again (no resume: a new encode, new checksums).
  3. Read-back: HDE files against the checksums `arrirawhde` wrote as it wrote them (its
     ASC MHL, one per folder it writes), the other files against the card, every
     destination against the first; then our ASC MHL generation at the destination's root.
  4. The certificate lists the HDE files, each with the ARRIRAW clip it came from, the
     transcoder and its version, and the card size → HDE size.
  - Measured on 3 real ALEXA 35 clips (2026-12-09): 4.52 GB → 2.71 GB (−40 %), about
    1.5 GB/s from an SSD. The transcoder copies hidden files (`._*`, `.fseventsd`) of a
    folder: they are removed before the read-back.
  - Checked by Paul (2026-12-09): the HDE clips of a test card, graded in DaVinci Resolve 21
    (ACES), match their ARRIRAW originals.
  - `art-cmd verify <clip>` passes on HDE (frame CRCs). Comparing an ARRIRAW clip with its
    HDE (`verify` with two inputs) does not prove the picture identical: HDE stores the
    checksums of its compressed frames. Losslessness is ARRI's guarantee.
- **Create HDE** (kept, for a card already offloaded as ARRIRAW): encodes once from the sealed
  RAID copy into `<card>_HDE` beside it and copies that to the other drives. It adds the
  HDE beside the ARRIRAW; it never deletes the ARRIRAW.
- **Why encode once:** every encode writes a new MXF Instance UID, so two runs give two
  different checksums for the same clip.
- **The ASC MHL chain breaks by design:** the HDE files are new files. The certificate
  records the link instead (ARRIRAW clip → HDE clip and hash).
- **QC gate:** ARRI recommends keeping the ARRIRAW until the HDE has passed QC. With the
  HDE offload the ARRIRAW is only on the card: the log and the certificate say so. The UI
  never offers to delete ARRIRAW originals until a human ticks "HDE QC passed" (to do).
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
    after the other as before. Since 2026-12-08 OFFLOAD and COPY read ahead too (§ 3.1, image sequences).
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

Since 2026-12-07 the bridge also carries jobs (two-drive writes, restores, ejects), state and
progress: § 3.8, and the contract in `docs/bridge.md` (version 2).

### 3.8 Two drives, and Cockpit in control (Paul, 2026-12-07)

**Decisions**

- **Both LTO drives work at once**, and a write has three modes:
  - *single*: one tape, as today;
  - *spread*: the items split across two tapes, each drive writing its own (faster, one copy);
  - *duplicate*: the same items on two tapes: the source is read once and written to both drives
    in step, as OFFLOAD writes several disks, then both tapes are read back.
  An item is never split across tapes in any mode. One session per drive; a drive runs one job at
  a time.
- **Cockpit is the company's only database, and it controls AlphaReplica through an API.**
  AlphaReplica still pulls (decision 3 stands): it polls Cockpit every few seconds and POSTs back;
  the archive Mac opens no port and Cockpit never connects to it to command it. AlphaReplica stays
  usable alone, and the contract stays open JSON any planner can speak.
- **AlphaReplica's own catalogue is no longer the reference.** It remains what AlphaReplica wrote
  (its journal, the source of the export and of the index written on each tape, the catalogue of
  someone who runs AlphaReplica alone). It is never needed to restore: a request carries the tape,
  the paths, the sizes and the hashes Cockpit knows, so Canister-era tapes restore the same way.
- **Restore, the main scenario.** Somebody finds a file or a folder in Cockpit's catalogue and
  asks for it. AlphaReplica takes the job and waits for the tape in an available drive; Cockpit
  relays the message ("insert ARCLTO8_117 in drive 1"); the tape goes in; AlphaReplica restores
  the files and proves them against the hashes of the request; a progress bar runs in AlphaReplica
  and in Cockpit.
- **Where restored files land is a Cockpit setting**, not AlphaReplica code (for the company: a
  folder of the NAS share mounted on the archive Mac). They arrive at
  `<destination>/<TAPE>/<path on tape>`. AlphaReplica's part is a list, Settings › Tape ›
  *Restore only into*, like *Archive only from* for sources: a destination outside it is refused,
  and **with an empty list a restore asked through the bridge is refused** (a restore the operator
  starts by hand, choosing the folder himself, is not). A file already there is never replaced:
  identical (size and hash), it is skipped; different, it is left and the restore of that file fails.
- **Who clicks.** A restore starts on its own once the tape is in (read-only mount, allowed
  folders only, nothing replaced, and the person who asked inserts the tape). A write from Cockpit
  keeps its Start in AlphaReplica, where the operator sees each source and tape path (a tape
  cannot be un-written, a new one gets formatted), unless Settings › Tape › *Start writes from
  Cockpit without asking* is on (off by default; it needs every tape named, every item assigned,
  and a non-empty *Archive only from*). The company turns it on: a write from Cockpit may start
  without a click (Paul, 2026-12-07).
- **Drives.** A drive is available when no AlphaReplica session uses it and no other program holds
  it (`LTFSDriver.busy`: never opened then, not even to read a name). The tape asked for is used
  where it is if an idle drive holds it; otherwise AlphaReplica asks for it in a free drive; if
  every idle drive holds another tape it says which one to empty. **AlphaReplica ejects a tape
  only on request** (an eject job from Cockpit naming the drive and the tape), and only an idle
  tape nothing has mounted. A restore asks for the tape to be ejected once it is over (`eject: true`);
  a write never does (Paul, 2026-12-07). A tape is always identified again before it is used; AlphaReplica never
  writes a tape that is not the one named and never erases one for a job; a restore mounts read-only.
  **Read-only is LTFS's `-o ro`, not a guarantee**: AlphaReplica writes no file, but LTFS may still
  write an index on the tape at mount (it copies an index left only in the data partition to the
  index partition, "Recovery", or repairs an inconsistent volume) and at unmount (when the current
  index is not in the index partition). Only the cartridge's write-protect tab guarantees nothing is
  written (`docs/bridge.md` § 10). This holds for restores, indexes, ejects and every look at a tape.
- **Index a tape** (Paul, 2026-12-07): a job `index` (`docs/bridge.md` § 7b) takes an available
  drive, mounts the tape read-only, lists every file (path, size, date) from the LTFS index and,
  with `hash: true`, reads every file for xxh64 and xxh128 (some 11 hours for a full LTO-8). The
  tape is then recorded as indexed by AlphaReplica (`origin: "replica"`, `formatted` kept, files no
  longer on it dropped, the hashes of a file of unchanged size kept) and the export rewritten. It
  starts on its own and can be cancelled. The read of a tape before an append (step 1) is the same
  code (`TapeIndexer`).
- **Cockpit's catalogue in AlphaReplica** (Paul, 2026-12-16: « une manière simple d'importer le
  catalogue de disques / bandes LTO de Cockpit afin de pouvoir désarchiver une tape déjà indexée »;
  through Cockpit's API; LTO first, disks later): `docs/bridge.md` § 1b. *Import Cockpit's
  catalogue* (Settings › Tape › Catalogue, and Find & restore's Cockpit row; `replica catalog
  import-cockpit`) reads the volumes whose fingerprint changed, page by page, checks each whole, and
  records it (`TapeCatalog.recordImportedVolume`: origin `cockpit`; a tape AlphaReplica wrote is
  completed, never changed; a tape AlphaReplica formatted or erased after Cockpit read it is
  skipped; one Cockpit no longer lists leaves). Imported tapes are not exported. A restore from them
  is the usual one, verified against Cockpit's xxh64. Disks are listed by Cockpit and counted, not
  imported yet (restoring from a disk is COPY's job). Cockpit lists only what its « LTO COBALT » and
  « HDD COBALT » folders hold (not a client's tapes, not the productions' IN/OUT disks). Canister-era
  xxh64 values may be in the other byte order or in decimal (MHL v1's `<xxhash64>`; nobody kept which):
  a restore compares the three forms of the value (`XXH64Forms`). Tests: `CockpitCatalogueTests`.
- **Cockpit is Cobalt's, not everyone's** (Paul, 2026-12-16): no CE/OSS branches; one `main`, the
  Cockpit code in its own target `ReplicaCockpit` (bridge v1, composition ledger, catalogue import),
  and the app shows nothing of Cockpit until an address is set (Settings › Tape › *Connect to a
  Cockpit server…*; TAPE's Cockpit sections, its Import row). Snapshots: `--no-cockpit`.
- **Canister's catalogues**: not used at the company. The import stays, in Settings › Tape only
  (no longer on the TAPE screen), and in the CLI.
- **The export describes each tape whole** (after the review of Cockpit's importer, 2026-12-07):
  `tapes.json` says when AlphaReplica last formatted a tape (`formatted`), and before appending to
  a non-blank tape it has no catalogue for, AlphaReplica reads that tape's file list from its LTFS
  index into its catalogue. Cockpit never refuses a tape's catalogue: it replaces its own when
  AlphaReplica's holds everything it knew, completes it otherwise (AlphaReplica wins per path),
  and replaces it entirely when `formatted` is later than its own (`docs/bridge.md` § 1).

**What the code does today** (read 2026-12-07; what the steps below change)

- `TapeModel` has one `session`, one `busy`, one `settings.drive`; `refreshDrive` ends by
  unmounting the drive; compositions are fetched on demand.
- `TapeRestore.restore` needs the local catalogue for the hashes, mounts the tape **read-write**
  (`driver.mount(drive:)`), has the engine walk the whole tape to find the files asked for,
  compares hashes only once everything is copied, and leaves a file that differs from the catalogue
  under its final name.
- `CopyEngine` already writes N destinations in step from one read, lets a destination that fails
  drop out of a file without stopping the others, reads every destination back in parallel, and
  never replaces a different file: *duplicate* is mostly `TapeSession`'s work. It tries a failed
  destination again at every file.
- `TapeCatalog` opens SQLite without a busy timeout (app and CLI share the file): a second writer
  fails at once, and a unit sealed on tape whose rows could not be added is reported failed.
- `LTFSDriver.busy`, `preflight` and `replica tapes` look at drive 0; `refuseIfBusy` lets another
  AlphaReplica process (the CLI beside the app) use a mount this one made.
- Reading a tape's name (`loadedTape`) is a whole read-only mount; nothing ejects a tape.
- Found by the review of Cockpit's importer: `upsertTape` never changes a tape's `origin`
  (`TapeCatalog.swift:113`); a loaded tape the catalogue does not know is planned as empty
  (`TapeModel.swift:286`); the Canister import replaces rows AlphaReplica wrote with rows that have
  no size or hash (`INSERT OR REPLACE`, `TapeCatalog.swift:129`); the export leaves the `.jsonl` of
  tapes that left the catalogue; `replica tape format` does not tell the catalogue, and its
  `--erase` leaves the erased tape's entries.

**Limits of the hardware, to measure before promising**

- *Spread* is faster only if two drives write at full speed at once. Both sit behind one SAS
  adapter in one Thunderbolt enclosure, and the write path already has a host-side limit (164 MB/s
  with the GPU idle, 258 MB/s with `FullSpeedHold`); nobody has measured two writes at once. The
  share must also feed two drives (500–600 MB/s; it gave 715 MB/s to one session reading ahead,
  277 MB/s without).
- *Duplicate* moves both tapes at the pace of the slower at each moment: one drive's pause (its
  index every 30 minutes, its slow minute now and then) stops the other, which may then have to
  reposition. Expect less than a single write's speed; still one read of the source and one
  session instead of two.
- An LTO-8 drive reads LTO-7 and LTO-8 tapes, nothing older: a restore from an older tape cannot
  be done here, and Cockpit should say so before asking for the tape.
- Canister-era tapes carry `xxh64` only, and some files none: those are restored and reported as
  not verified against the archive.

**Implementation plan** — steps that can each be built, tested and released alone, in this order.
"Simulated" is `FolderTapeDriver` (a folder per tape); "the fake planner" is a test double that
answers the bridge's four routes inside the test process (`URLProtocol`, no socket), as cloud tests
use rclone's local backend. On the archive Mac: Canister paused as usual, the scratch tape (a
second one is needed for steps 5 and 6), test binaries in `~/AlphaReplica-test/`, never a
production tape without Paul.

0. **Measure, no code.** On the archive Mac, with two scratch tapes: two `replica tape write` at
   once, one per drive (speed of each against one alone, from the share and from the local SSD);
   how long `ltfs` takes to answer for an empty drive and for a loaded one; whether LTFS's `eject`
   mount option ejects the tape at unmount on these drives. Decides how much *spread* is worth,
   how often drives can be looked at, and whether eject goes through LTFS. Since 2026-12-08 also the
   drive probe (TEST UNIT READY): its answer for an empty drive, a cartridge in the mouth and a loaded
   one, how long it takes, that nothing reloads an ejected cartridge while the app runs with a
   restore waiting, Reload from the card, and a cartridge taken out and pushed back in.
1. **Catalogue: two writers, and the review's fixes.** — **done 2026-12-07** (simulated; the
   archive Mac check below remains). As planned, plus: `TapeDriver.tapeInfo(in:)` (name, volume
   UUID, free space in one mount) came forward from step 3, since the plan needs the tape's own free
   space; formatting is one call for the pane, the CLI and a session (`TapeFormatting.format`), which
   refuses a name the catalogue lists files under for another tape; rows a session could not add wait
   in `tapes-pending/` beside the catalogue and go in at the next session, export or start; a
   Canister import skips a tape AlphaReplica formatted after Canister catalogued it, and never touches
   a file AlphaReplica wrote (it has an xxh128); `replica tape format` takes `--catalog`. The read of
   a tape before an append is `TapeIndexer`, shared with the index job (7b).
   - `TapeCatalog.swift`: `sqlite3_busy_timeout`, write transactions opened `BEGIN IMMEDIATE`;
     a `formatted` date per tape (new column, added to an existing file when missing) and
     `Tape.formatted`; `upsertTape` turns `origin` to `replica` when AlphaReplica writes;
     `updated` also set when a session ends; an import mode for `addFiles` that never replaces a
     known size or hash by nothing.
   - `CanisterImport.swift`: uses that mode. `TapeSession.swift`: a unit sealed on tape whose
     rows cannot be added is reported sealed with a warning and the rows are kept to be added
     later; `formatIfBlank` records the format date; before appending to a non-blank tape with no
     file in the catalogue, the tape's file list is read from the mount into the catalogue (with
     the hashes of the tape's own `AlphaReplica/<TAPE>.jsonl` when it has one, else none);
     `CatalogExport.exportAll` writes `formatted`, deletes the `.jsonl` no tape claims, and runs
     one export at a time (a lock file: app and CLI).
   - `TapeModel.swift`: `format` records the date; `plan` takes a loaded tape's free space from
     the tape, not from the catalogue. `replica/main.swift`: `tape format` records the tape and
     its date, `--erase` removes the erased tape's entries, as the app does.
   - Tests (`TapeTests`): two processes adding files to one catalogue; a Canister import run
     again over a tape AlphaReplica wrote keeps sizes and hashes; `origin` changes at the first
     write; an unknown simulated tape holding files is indexed before the append and exported
     whole; a stale `.jsonl` goes; `tapes.json` carries `formatted` after a format (app model,
     CLI, blank tape in a session) and an old `tapes.sqlite` opens.
   - Archive Mac: export read by Cockpit's importer after appending to a tape Canister wrote.
2. **Canister import in Settings.** — **done 2026-12-07** (Settings › Tape › Catalogue: the export
   folder, *Export now*, *Show in Finder*, *Import Canister's catalogues…*; TAPE keeps its Export
   button; `--snapshot-settings` takes `--height N` to see a long tab whole). `TapeWorkspace.swift` (the button and the empty list's
   sentence go), `SettingsWindow.swift` (`TapeSettingsView`: a *Catalogue* section with *Import
   Canister's catalogues…*, the export folder, *Export now*). `TapeModel.importCanister` and
   `replica catalog import-canister` unchanged. Checked with `--snapshot --tape` and
   `--snapshot-settings --tab tape`.
3. **Drives: a simulated library with several drives, one lock per drive, a scheduler.** — **done
   2026-12-07** (simulated; the archive Mac check below remains). `FolderTapeDriver(library:driveCount:)`
   keeps what each drive holds, and which one "another program" holds, in the library
   (`.drives.json`), so the app and `replica --simulated LIBRARY` see one library; a speed is kept
   file by file and a failure empties every file written once the limit is passed (`copyHooks`). Each
   driver claims a drive through a lock file (`flock`, LTFS: beside the mount points) for each look,
   mount and format, and a session for its whole length (claims nest); `holder(of:)` names another
   program (process list) or another AlphaReplica process (the lock's pid) without opening the drive.
   `TapeDriveScheduler` (`TapeDrives.swift`): the § 10 decision table (plus *look first* while a
   drive's content is unknown), when to look again, jobs started as their tapes arrive. `replica
   tapes` lists every drive and who holds it (`heldBy` in `--json`; `busy` kept for 0.2 readers).
   Found on the way: `TapePath.destination` refused every item on a tape under `/private/tmp`
   (Foundation drops "/private" only from paths that exist); `TapeFormatting` now refuses any name
   the catalogue knows (two cartridges, one name), not only one with files. Not wired into the app
   yet (step 4): it still works with one drive.
   - `TapeDriver.swift`: `FolderTapeDriver` with N drives (`load(_:in:)`, an optional speed, a
     failure injected on one drive after so many bytes, a drive "held by another program");
     the protocol gains `mount(drive:readOnly:)` and `tapeInfo(in:)` (name, volume UUID, free
     space in one mount); `LTFSDriver`: a lock file per mount point (`flock`) so two AlphaReplica
     processes never share a drive, the `eject` mount option, `preflight` over every drive.
   - New `TapeDrives.swift`: `TapeDriveScheduler`: what each drive holds and since when, who
     uses it, which drive a tape should go in (`docs/bridge.md` § 10), when to look again.
   - `replica/main.swift`: `replica tapes` reports every drive and who holds it.
   - Tests: the decision table (tape already in an idle drive; an empty drive; another tape idle;
     everything taken; a drive held by another program is never opened); a tape "inserted" while
     a job waits is found, in whichever drive; two driver instances cannot take one drive.
   - Archive Mac: `replica tapes --json --loaded` with a tape in each drive, and with the other
     LTFS program holding one.
   **Review of steps 1–3** (2026-12-07, "not ready for the archive Mac"; fixed the same day, simulated —
   the LTFS parts below are unchecked on real drives):
   - Tape safety. Formatting reads the tape again under the drive's claim and formats only the
     volume the operator confirmed (`TapeFormatting.format(…, confirmed:)`; the pane passes the name
     typed, `replica tape format` its `--erase`); a cartridge swapped since is left alone. `unmount`
     is refused unless this driver holds the drive, and `refreshDrive` no longer unmounts.
     `TapeDriver.verifyMount` (LTFS: statfs says an `ltfs` mount at the mount point, writable when
     asked, volume name the tape's; this driver holds the drive): a session checks it before each
     item, before each seal and about every second while writing (`MountWatch` in the engine's
     `beforeChunk`; since the second review a cheaper check, below), and stops with `Result.stopped` — nothing more written, no tape index into a
     bare mount point. `--simulated` uses `LIBRARY/.catalogue/tapes.sqlite`, and the simulated
     format never removes a folder other than the erased tape's. `TapeIndexer` lists every file
     (hidden ones too) except `AlphaReplica/<TAPE>.jsonl` and a stopped write's `*.replica-partial`
     (not a file of the tape: catalogued, it named a file gone once the item was written again), throws on any unreadable folder or file
     and when the mount goes (checked before and after), and nothing is recorded then — the read
     before an append too, which then stops the session; `TapePath` reserves `AlphaReplica` itself
     and refuses a link that leads nowhere. A restore mounts read-only; LTFS never hands out a
     writable mount as read-only (refused while this driver writes, else mounted again), and the
     simulated read-only mount takes the write permission off the tape's folders.
   - Scheduler and locks. Every look first asks who holds each unused drive (no drive opened); a
     drive let go is looked at at once; unknown drives are looked at before an `insert`; a failed
     look is retried every `failedEvery` (60 s) unless asked; blank-tape jobs get distinct proposed
     drives (`decide(for:)`, `proposals`) and a blank is the job's proposed there; `giveBack` makes
     the drive unknown unless told what it holds. A claim waits 0.25 s for a lock someone only
     looks at (`holder`'s shared lock), a released lock file is emptied, and a remount keeps the
     claims as they are (`unmountClaimed`). `busyDrives` also sees `mkltfs` and `ltfsck`; the app
     no longer runs `ltfs -o device_list` while a drive is held. (Corrected by the second review:
     `ltfsck` has no `-d`; it takes the drive as its first operand, `ltfsck 1`.)
   - Catalogue. Rows kept for later are batches with tape, time and mode (index rows replayed
     `keepKnown`); a format or removal drops the tape's earlier batches; a format the catalogue
     cannot record after three tries waits as a batch, and if that fails too the error says the old
     entries are still listed. An erased tape leaves a record (`erased` table, `erased.json`), so a
     Canister import does not bring it back; Canister's catalogue day is compared with the format's
     day (on the same day, with the folder's time). Paths are kept in NFC; `formatted` to the
     second; an export from an empty catalogue deletes nothing; opening an up-to-date catalogue
     only reads it (`openTimeout`), and the app opens it again later when it could not at launch
     and adds kept rows in the background. One unreadable file no longer stops an index's hashing
     (`Result.unreadable`), and the start blocks are read once.
   - Tests: `TapeSafetyTests` (30, the reviewer's probes among them).
   **Second review of steps 1–3** (2026-12-07; fixed the same day, simulated — the LTFS parts are
   unchecked on real drives):
   - A failed check stops the session (N1). `MountWatch` keeps its failure, and the session now stops
     on it (`checkBeforeNext`) instead of asking the driver again, which could answer fine: no more
     items written with folders and empty `.replica-partial`, no item reported as a failed read of
     the source, no tape index. Every check is tried `mountTries` (3) times, `mountRetryPause`
     (0.5 s) apart, before it counts (a statfs on LTFS is a drive operation). The watch is rearmed at
     each item, so the item's first chunk is checked.
   - Watch cost. The per-second check is `TapeDriver.verifyMountQuickly`: on LTFS a `stat` of the
     mount root and of its parent (the root must be the device mounted there — recorded at mount —
     not its parent's) and the `ltfs.volumeName` attribute, which LTFS answers from memory; no
     statfs, which LTFS answers with TEST UNIT READY and a capacity query. `verifyMount` (statfs,
     read-only flag, name) stays before each item and each seal.
   - Bytes on the Mac's disk. Before every mount (`mountClaimed`) and after a stop, the bare mount
     point is looked at (`clearBareMountPoint`): empty folders, empty `.replica-partial` and
     `.DS_Store` are removed; anything else is described (paths, size), never deleted, and the
     mount is refused until somebody moves it away. Not done: making the bare folder mode 0555 —
     whether macFUSE still mounts on it was not checked (no FUSE mount on the development Mac).
   - Catalogue (N2). Schema 2 (`PRAGMA user_version`): opening an earlier catalogue turns every
     decomposed path into NFC once, in the opening's transaction, merging the rows of one file
     (more hashes, then the later date; the other fills the gaps, hashes only for an equal size);
     before, once, `VACUUM INTO tapes.sqlite.before-nfc` when any row changes. The app re-exports;
     the CLI says so. An up-to-date catalogue is still only read.
   - Drives. The app keeps the last full list of drives and marks the held ones (N3). A drive whose
     look failed no longer hides an `insert` into an empty drive (N4). `tapeInfo` reads and unmounts
     a mount left by an AlphaReplica that is gone (its `ltfs`, started with `-f`, stays a child of
     the process that started it and is adopted by launchd, parent 1, when that process dies; one
     started by this process but held by no driver counts too) and refuses one another living
     process started. `busyDrives` parses `mkltfs` and `ltfsck` as their getopt_long does.
   - Rows kept for later (N5). `addFiles` records a format of the same tape waiting beside the
     catalogue first; if it still cannot, the rows wait behind it, dated after it, so `addPending`
     applies the format first. `recordIndex` does the same; a waiting format older than the format
     the catalogue knows is dropped.
   - Smaller: a writable mount LTFS made read-only says why (its messages: 14019I write-protected,
     14071I/14073I/14074I/12064E full, 14078I older generation); final unmount failures of sessions
     and restores are reported; an empty catalogue leaves `tapes.json` and `erased.json` alone; the
     app's simulated library uses `LIBRARY/.catalogue/tapes.sqlite` and `LIBRARY/.catalogue/export`.
   - Tests: `TapeReview2Tests` (15; the reviewer's scenarios for N1 and N5 among them).
   **Final review of the tape work** (2026-12-07; fixed the same day, simulated and with test seams
   — the LTFS parts are unchecked on real drives):
   - Mounted is never decided by statfs alone (F1). LTFS answers statfs with drive commands, so it
     fails while the tape is still mounted when the drive does not answer; the unmount then
     returned without `umount`, gave the drive back, and the cleaner walked the mounted tape.
     `LTFSDriver.mountSign` now takes four signs — statfs, the mount root's device (`lstat`, not its
     parent's, as `verifyMountQuickly`), a mount root that cannot be read, an `ltfs` in the process
     list for that mount point —, and the bare mount point is cleaned or reported "on the Mac's
     disk" only when none says mounted. `unmountClaimed` runs `umount` when statfs or the device
     says mounted, waits for the `ltfs` to exit, and throws (the drive kept) when it does not, or
     when the mount is still there; `mountClaimed` never mounts over, nor cleans, a mount statfs
     does not see.
   - The copy before a merge (F2). `VACUUM INTO` a temporary name beside it (a stale one removed),
     checked (`quick_check`, as many files as the catalogue), flushed, renamed. An existing
     `tapes.sqlite.before-nfc` counts only if it is a plain file and a sound catalogue, otherwise it
     is replaced (a link included, never followed); a folder there stops the merge, nothing changed.
   - Rows 0.2.8 still adds decomposed (F3; decided: robust, no rule for the operator). Schema 3:
     two plain SQL triggers note every row added or renamed with a path that is not plain ASCII in
     `nfc_pending` — 0.2.8 runs them without knowing —, and AlphaReplica forgets, inside each of
     its own write transactions, what they noted of its own (NFC) rows. `hasPathsToMerge` reads
     one row (`nfc_pending … LIMIT 1`) at each opening; `mergeDecomposedPaths` looks only at the rows noted (every
     non-ASCII row once, after an upgrade from schema 2 or earlier), takes the copy first when a row
     will change — the first at `.before-nfc`, kept for good, later ones at `.before-nfc-latest` —,
     and merges a thousand rows per transaction. Opening no longer merges: the app does it in the
     background, the CLI at `openCatalog`. A merge that fails leaves the notes, and runs again at
     the next opening.
     *Living with 0.2.8.* 0.2.8 sets no busy timeout: while 0.3 writes, its writes fail at once (a
     session's item then reported failed though sealed on tape; an index job, or the next session's
     read of the tape's LTFS index, catalogues it). 0.3 waits up to 30 s for 0.2.8. A merge holds
     the write lock a thousand rows at a time and pauses between (as long as the transaction took,
     10–100 ms): a 0.2.8 write that comes in a pause gets in, one that comes during a transaction is
     refused — a merge of 600,000 rows refused most of 0.2.8's writes for 25 s before the pause; the
     CLI says so before merging 10,000 rows or more. **0.2.8 records neither `formatted` nor
     `erased`**: a tape 0.2.8 formats keeps the format date 0.3 last recorded (or none), and a tape
     it erases under another name leaves no `erased` record (a Canister import may bring it back).
   - The app (F4). The catalogue is opened off the main thread (`openCatalogue`, status « Opening
     the tape catalogue… » then « Updating the tape catalogue… » in the TAPE pane, the merge on a
     connection of its own); a failed opening is shown in the pane (with *Try again*) and logged;
     an action that needs the catalogue says so and opens it again (`catalogueFor`); a format is
     refused without it, as the CLI's.
   - Links and stops (F5). The mount point itself is looked at with `lstat`: a link is refused,
     never followed. `replica tape write` stops on SIGINT, SIGTERM or SIGHUP (an SSH session that
     dropped) as Stop does in the app (the tape unmounted cleanly), and quits at once on a second
     INT or TERM (a HUP never: a dropped session sends two); SIGPIPE is ignored meanwhile. A stopped
     item says « Run the session again » (`TapeSession.stoppedWhy`), not the copy engine's « resume
     the job ». The app says again « unmounted a
     tape an earlier AlphaReplica left mounted » (`TapeInfo.unmountedLeftover`).
   - Tests: `TapeFinalReviewTests` (16; the reviewer's probes M1–M5, K1–K2 and T1 among them).
4. **One session per drive in the app.** — **done 2026-12-07** (simulated; the archive Mac check
   remains), with the TAPE workspace Paul approved that day (see *TAPE workspace* below).
   `TapeModel` keeps a `DriveInfo` per drive (what it holds, who holds it, this app's mount and
   activity) and a `TapeJob` per write, duplicate or restore (phase, progress per tape, sealed and
   failed items per tape); every job takes its drives from `TapeDriveScheduler` and gives them back.
   `checkDrives` leaves a drive in use (a job, a mount) alone, names a held one without opening it,
   and reads the others. A job whose tape is not in yet waits (« Insert ARCLTO8_118 in drive 1 »)
   and starts when a look finds it (the scheduler's timing; at once with the simulated library).
   `settings.drive` is the drive *One drive* writes with and the one proposed first. The updater
   waits while any job, mount or drive action runs (`busy`). Approximation: each session takes its
   own `FullSpeedHold` (two GPU loops during a spread) instead of one shared hold.
   The plan was: `TapeModel.swift` (sessions, progress and log per
   drive; `refreshDrive` leaves a drive in use alone; `settings.drive` becomes the drive proposed
   first), `FullSpeedHold.swift` (one hold shared by the sessions), `TapeWorkspace.swift` and
   `SessionChart.swift` (a card per drive: tape, job, bar, speed), `Snapshot.swift`,
   `SelfTest.swift` (two simulated drives writing two tapes at once). The updater waits for every
   drive. Archive Mac: two single writes at once from the app.
5. **Duplicate: one read, two tapes.** — **done 2026-12-07** (simulated), with one difference:
   the duplicate is `TapeSession.writeDuplicate(units:targets:…)` in `TapeDuplicate.swift`, beside
   `write`, not `write` taking several targets — `write` and its checks were under review that day
   and were left untouched; `writeDuplicate` repeats them per tape (identity and room on both before
   a byte is written or a blank formatted, `verifyMount` retried, a `MountWatch` per tape, the index
   synced per tape before the read-back, catalogue and on-tape index per tape) and the two should
   become one call once the review has landed. A tape that fails is dropped through the engine's new
   `CopyTestHooks.destinationGate` (the gate closes a destination for the rest of the job; the other
   is read back and sealed). The app counts a film archived only when sealed on both tapes (it then
   leaves the list; the seal line and the notification say « on both »). CLI `replica tape write …
   --tape A --drive 0 --tape B --drive 1 --duplicate`. Tests: `DuplicateSessionTests` (both sealed
   with the same hashes; drive 1 failing: A sealed, nothing of B catalogued; a wrong tape or a tape
   too small: nothing written on either; the same drive or tape twice refused),
   `DestinationGateTests`. Not done: the « source opened once per file » engine-hook test (the
   session builds its own hooks).
   - `TapeSession.swift`: `write` takes several targets (tape and drive); every target mounted
     and checked (right tape, room for everything) before a byte is written; one copy job with
     one destination per tape for the write pass and for the read-back; the LTFS index, the tape's
     own index and the catalogue per tape; a result per tape. Today's call is the one-target case.
   - `CopyEngine.swift`: a destination that keeps failing is dropped for the rest of the job
     instead of being tried at every file; a deeper read-ahead when there are two tapes.
     `TapeSessionProgress.swift`: bytes per drive.
   - `TapeModel` / `TapeWorkspace`: Single · Spread · Duplicate when two drives hold tapes;
     `replica tape write … --tape A --drive 0 --tape B --drive 1 --duplicate`.
   - Tests: both simulated tapes sealed, same files and hashes in the catalogue, the source opened
     once per file (engine hook); a write failure injected on drive 1: tape A sealed, tape B's
     items failed, nothing of B in the catalogue; a tape too small or wrongly named: nothing
     written on either.
   - Archive Mac: a duplicate of the 95 GB folder on two scratch tapes: speed against a single
     write, what one drive's pause does to the other; both tapes read by Cockpit's importer.
6. **Spread.** `TapePlanner.swift` (`spread`: items balanced across the tapes by bytes, within
   each tape's real free space, an item never split; an assignment given from outside is checked,
   never changed), `TapeModel` (one session per tape, started as its tape arrives), CLI
   `--spread`. Tests: planner cases; two simulated sessions in parallel, one tape arriving late;
   a result per tape. Archive Mac: only if step 0 showed a gain.
   — **done 2026-12-07 in the planner and the app** (simulated): `TapePlanner.spread` (biggest
   first to the tape with the fewest bytes planned that still has room, sizes rounded up as
   `fill`, the operator's order kept within a tape, what fits nowhere left for later) and
   `checkSpread` (an outside assignment checked, never changed); `duplicate` (the best fill of the
   smaller tape, on both). The app plans the free drives' tapes (a named tape's real free space;
   a blank or empty drive gets the next new name, consecutive across the drives) and starts one
   session per drive, each as its tape arrives. Tests: `SpreadDuplicatePlannerTests`; the
   self-test writes two films on two drives at once. Not done: the CLI `--spread`, and a test of
   one tape arriving late (the waiting path is exercised by the restore that waits).
7. **Restore from a request.**
   - New `TapeRestore.swift` (out of `TapeSession.swift`): restores from a list of files with
     sizes and hashes, without the catalogue; read-only mount; only the files listed (no walk of
     the tape), in the order they lie on the tape (`ltfs.startblock`) when LTFS says; a file
     already at the destination with the expected hash is skipped before the tape is read, any
     other is left and reported; one outcome per file.
   - `CopyModel.swift` / `CopyEngine.swift`: a job can name its files instead of scanning, and
     carry the hashes expected of them: a file read from the source that differs never gets its
     final name (one more read first).
   - `TapePath.swift`: the destination (`<destination>/<folder>/…`): inside *Restore only into*,
     links resolved, already there, on a mounted volume when under `/Volumes`; the empty-list rule.
     `Settings.swift` (`restoreRoots`, default in `init(from:)`), `SettingsWindow.swift` (the
     list). `TapeModel.restoreSelected` goes through the same code with the catalogue's rows as
     the request; `replica tape restore --request file.json`.
   - Tests: restore with an empty catalogue from a simulated tape; a file damaged in the library:
     `hash_mismatch`, nothing under its name, the others restored; identical file skipped with
     the tape's copy never opened; a different file in the way untouched; `..`, an absolute path,
     a link on the tape, a destination outside the list, an empty list: refused before any mount;
     a request with `xxh64` only, a file with no hash (`restored_unverified`), NFC against NFD
     names; a stop in the middle leaves no partial file.
   - Archive Mac: one file and one folder restored from the scratch tape to a test folder of the
     share, then (read-only, with Paul) one file from a tape Canister wrote and one from an LTO-7.
7b. **Index jobs** (added 2026-12-07). Done already, with step 1: `TapeIndexer.swift` (list from
   the mount, optional xxh64 + xxh128 in tape order, progress `indexing` / `hashing`, cancel) and
   `TapeCatalog.recordIndex` (the tape's rows replaced, hashes of unchanged sizes kept, `origin`
   replica, `formatted` kept); tests in `CatalogueTests`. To do with step 8: the runner claims an
   `index` job only for an available drive, checks it again at start (`in_use`, `busy`, `empty`,
   `blank`, `other_tape`), mounts read-only, runs the indexer, exports, ejects when asked, reports
   `{ tape, files, bytes, hashed }`. Archive Mac: the scratch tape indexed with
   and without hashes, then (read-only, with Paul) a tape Canister wrote; Cockpit's importer reads it.
   **Done 2026-12-16 in the app and the CLI** (Paul: « désarchiver une bande qui n'est pas indexée et
   qu'on a simplement branchée »; read on a click, never on its own — LTFS may write an index at
   mount, § 10): a drive card whose tape is not in the catalogue says « To restore from it, read it
   first » with *Read its contents*; the ⋯ menu has *Read its contents* and *… and every file
   (hours)*; a tape mounted to browse is read from that mount. `TapeIndexer.readTape` (one read-only
   mount, the name checked on it, unmounted after) and, without `hash`, `TapeHashHarvest`: the
   hashes the tape's own lists give — every `ascmhl/` history (Hedge, AlphaReplica) and every legacy
   `.mhl` (Canister, ShotPut; paths from the list's folder, else from the tape root) — read in tape
   order (`ltfs.startblock`), for files of the same size only. The tape then opens in Find & restore;
   a file with no hash is restored, read back from the destination, and said « checked against the
   tape only ». CLI `replica tape index [--drive N] [--tape NAME] [--hash]`. Tests:
   `TapeReadContentsTests`; self-test: a tape written elsewhere read on a click, then restored. Not
   done: the bridge's `index` job (step 8). Not tried on a real drive yet.
8. **The bridge, version 2: client, job runner, reporter.**
   - New `Sources/ReplicaTape/Bridge/`: `BridgeContract.swift` (the JSON of `docs/bridge.md`,
     its checks and limits), `BridgeClient.swift` (`sync`, claim, file pages, result; no
     redirect, size limits; falls back to today's `CockpitBridge` for a version 1 planner),
     `BridgeRunner.swift` (claims and leases, jobs handed to the scheduler and the sessions, the
     state sent at each `sync`, results written to disk then sent until answered, one runner per
     Mac by a lock file, claims kept across restarts).
   - `TapeModel.swift` (owns the runner; *From Cockpit* lists jobs: Start, Decline, Stop),
     `Settings.swift` / `SettingsWindow.swift` (*Accept jobs from Cockpit*, *Start writes from
     Cockpit without asking*, the Mac's name for Cockpit), notifications ("Cockpit asks for
     ARCLTO8_117 in drive 1"). `CockpitBridge.swift` stays for version 1, one release.
   - Tests (fake planner + simulated library): a claim answered twice; two runners, one job, one
     run; a lease lost before the tape arrives: not started; the planner silent during a job: it
     ends, the result leaves from disk after a restart; cancelled before and during; a refused job
     says why; a restore that waits, the tape "inserted", restored, reported per file; a
     duplicate write reported per tape; a version 1 planner still served; oversized and malformed
     answers. `--selftest` runs a restore and a write through the runner.
   - Requirements from the contract's precisions of 2026-12-07 (`docs/bridge.md`): each job's
     `seq` is kept on disk with its claim and never goes back after a restart (not done yet: there
     is no client); no `null` is ever sent (an absent value is an omitted key); every `tapes[]`
     part of a result names its tape, and the items of a drive that never identified its tape go to
     the top-level `failed` with the reason in `message`; `not_yours` drops the job and claims it
     again if still wanted; a job that went back to `queued` under a live claim is simply reported
     again in `sync` (a claim again is allowed).
   - Archive Mac: against a test Cockpit first, then production: a write confirmed in
     AlphaReplica, a restore with nobody at the keyboard.
9. **Eject, and seeing a tape arrive.** Eject jobs through LTFS's option if step 0 confirmed it.
   Started 2026-12-07 for the TAPE workspace: `TapeDriver.eject(drive:tape:)` and `canEjectBlank`.
   Every driver refuses a drive that is mounted (« unmount it first »), claimed by a session or
   held by another program, and, with a name, a drive holding another tape. `FolderTapeDriver`
   empties the slot; `LTFSDriver` mounts read-only with `-o eject` and unmounts (docs/bridge.md § 7)
   — **not yet tried on a real drive** (step 0), and a blank tape cannot be ejected that way (the
   card says to use the drive's button). Drivers without eject throw « not available yet ».
   Since the review below: claimed exclusively, looked at after (« ejected » only when the drive
   answers empty), one mount when a look named the tape under two minutes ago.
   `replica tape eject --drive N [--tape NAME]`. Tests: `EjectTests`, `LTFSEjectTests` (the
   arguments; a held or claimed drive refused before ltfs runs).
   Later, a small SCSI helper (TEST UNIT READY, READ ATTRIBUTE for the volume name, UNLOAD,
   through IOKit) would see a tape arrive and read its name without mounting it, and eject a
   blank tape; it belongs with phase B.
   **Review of the two-drive code** (steps 4–6 and 9, 2026-12-07; fixed the same day, simulated and
   with a fake `ltfs` — the LTFS parts are unchecked on real drives):
   - Duplicate (`TapeDuplicate.swift`). Only the drives the session mounted are unmounted on an early
     throw (a mount that was refused may be another process's: its `defer` used to unmount it). A
     blank tape is checked against its generation's nominal room before any is formatted, and a
     refusal after a format names the tapes formatted (new, empty volumes in the catalogue). The room
     is counted whole, and the message says so: LTFS gives no room back, so what a stopped attempt
     left on a tape still counts (a retry may be refused though a file already there at full size
     would not be written again — kept on the safe side). Two generations (by name) are refused
     unless `mixedGenerations`; each tape is catalogued with its own. A stop says
     `TapeSession.stoppedWhy`. The gate asks the mount watch too (at an item's first ask, then once a
     second): the read-back reads no source chunk, so a tape that left during it was seen only after
     the engine had written its seal. Not done: `write` still has no such gate (a tape that leaves
     during its read-back makes the reads fail; only the instant between the last read and the seal
     is uncovered), and `write` and `writeDuplicate` are still two calls.
   - `Result.unresolved` (also in `warnings`): a failed final unmount, bytes a stop left on the Mac's
     disk, sealed rows kept nowhere. `replica tape write` prints every warning per tape and exits 1 on
     these (single and duplicate; rows kept for later are not one), refuses `--tape`/`--drive` twice
     without `--duplicate`, and the duplicate prints its progress per tape.
   - Claims and ejects. `DriveLocks` has an exclusive claim, taken only when this driver holds none
     (in one step), during which only its own thread nests claims; ejects use it
     (`TapeDriver.claimExclusively`), so neither a session of the same driver slips in nor an eject
     runs under a session's claim. `TapeEject.ejectAndLook`: after an eject the drive is looked at,
     « ejected » only when it answers empty (no mount then), else the tape still in it is named
     (app, CLI exit 1). `eject(drive:tape:identified:)`: a tape a look named under two minutes ago is
     ejected with one `-o ro -o eject` mount (the name checked on it; a different volume comes out all
     the same and the error says so), otherwise read first as before. `mount(drive:readOnly:
     ejectAtUnmount:)` joined the protocol; a restore that ejects (`TapeRestore.restore(eject:
     identified:)`) restores from one read-only mount that ejects at its unmount, instead of mount,
     unmount, and a mount to eject. docs/bridge.md § 10 says every mount may let LTFS write an index.
   - The app (`TapeModel`). A job on a drive mounted read-only to browse takes the mount over
     (`TapeDriveScheduler.take(handingOver:)`, `TapeDriver.takeOverBrowseMount`: unmounted under the
     job's own claim) instead of failing on "runs another job (mount)"; a waiting restore says a
     refusal once. A composition (bridge v1) is reported once no job of it runs or waits and every
     item still listed has been tried, with each tape's items from all its jobs (a Spread is two) and
     `failed` = what no job archived (a duplicate's: not sealed on both) — one report, the v1 shape
     carries several tapes (`CockpitBridge.Archived.report`); only jobs writing its items carry it,
     and `fromComposition` is cleared only if still that composition. A finished session marks its
     drive as holding its tape only when it ended with it identified and unmounted. `nextNewTapeName`
     skips erased names. `checkDrives` asks again who holds a drive another program held (it was
     skipped as "in use", so a drive let go stayed "held").
   - Smaller: `checkSpread` rounds sizes as `spread`; the default serial of `replica tape format` and
     of the format sheet comes from the name (`TapeFormat.serial(forName:)`), not the date.
   - Tests: `TwoDriveReviewTests`, `TwoDriveEjectReviewTests`, `TapeModelLogicTests` (the reviewer's
     probes D1–D6, D8, D11, L1, L2, S1, M1, E1 among them; D6, D8, D11, L1 and E1 failed on the code
     before the fixes); `DuplicateSessionTests`' gate test now makes a tape leave, and the too-small
     test asserts nothing was formatted. Self-test: a restore from a tape mounted to browse.
   - On the archive Mac, still to see: LTFS's `eject` option (step 0), how long an empty drive takes
     to answer, and a named eject and a restore with one mount each.
   **Verification review of the two-drive code** (2026-12-08; fixed the same day, simulated and with a
   fake `ltfs` and a fake drive probe — nothing of it tried on a real drive yet):
   - A. An eject whose unmount failed no longer leaves the drive marked exclusive: the exclusive
     window belongs to a token (`ExclusiveClaim`), closed by `releaseExclusive` whatever the count;
     the mount is given up as a leftover (`LTFSDriver.abandonMount`) and the error says to check the
     drive.
   - B. `unmountClaimed` itself refuses a mount another living process's ltfs holds (not only its
     callers).
   - C. A job that could not take over a browse mount gives the drive back still mounted to browse,
     not as free.
   - D. One name and one tape place per item: two items with the same name (NFC, case ignored), the
     same tape path, or one inside the other are refused before any drive is touched
     (`TapeItems`), in `write`, `writeDuplicate`, and when the TAPE list or a plan takes an item
     already listed or in a job. The bridge v1 report is keyed by item id, names only at the end.
   - E. A composition (bridge v1) is reported once nothing of it is left to try: no job of it runs
     or waits and no item that failed is still listed (it may be tried again). The report is kept
     in `cockpit-compositions.json` beside the catalogue (`CompositionLedger`) and sent until the
     planner answers 2xx, every 30 s when due, with a pause doubling from 1 min to 30 min, after a
     restart too; what earlier jobs archived is remembered across restarts. docs/bridge.md § 12.
   - F and the seal. Right before each seal, in `write` and `writeDuplicate`, the engine asks
     (`CopyTestHooks.beforeSeal`): the mount watch's failure, else a fresh full `verifyMount`; a reason
     fails that tape's item without a seal. A watch failure seen after the read-back stops the tape
     with the watch's own reason.
   - Restore (Paul, 2026-12-08, « option 2 »). The restore mounts read-only *without* the eject
     option. Only after a restore verified against the catalogue is the tape ejected (one more
     mount with `-o ro -o eject` on LTFS; `TapeRestore.ejectIfDue`). A restore that fails or is not
     verified leaves the tape loaded, unmounted, ready for a retry; `ejectAfterFailedRestore = false`
     is the only behaviour. A failed restore is not followed by a look (no extra mount).
   - **Looks never load a cartridge.** An LTO drive leaves an ejected cartridge in its mouth, and
     LTFS loads such a cartridge back at every mount (`tape_load_tape`: TEST UNIT READY's
     « initializing command required », then LOAD) — so a look that mounts pulled back in a tape just
     ejected. `CTapeProbe` + `TapePresence.probeIOKit`: TEST UNIT READY through IOKit (the drives
     LTFS's IOKit backend lists, in its order: `SCSITaskUserClientDevice`, sequential access). The
     drive is opened for the command only, and that open is exclusive: SCSITaskLib opens the
     drive's user client (`IOServiceOpen`) in `IOCreatePlugInInterfaceForService`, so a drive
     another process holds cannot be opened (`REPLICA_PROBE_NO_INTERFACE`, « not ready », nothing
     sent) and, while the probe has it open, another program's open fails (`ObtainExclusiveAccess`
     is a no-op for this interface: not called). Answers (see the review below for the mapping):
     `empty`, `inMouth`, `loaded`, `notReady` — every outcome but a completed command is
     `notReady`. It is never sent while a session of ours holds the drive, another program has it
     mounted or is starting on it, or a tape tool runs (`LTFSDriver.presence`). Every automatic
     look — the scheduler, `checkDrives`, a waiting job's poll — asks first and mounts only a
     loaded cartridge (`TapeLook.info(mayLoad: false)`); an eject is confirmed by the probe, never
     by a mount. Only a driver with no probe at all (`presenceProbe` nil: tests) looks by a mount,
     and even then never at a drive AlphaReplica ejected until the operator acts on it.
   - **Ejected, and Reload** (Paul, 2026-12-08). The name of a tape AlphaReplica ejected is
     remembered per drive, with the time, while the probe says « in the mouth » (`EjectedTapes`,
     `.ejected.json` beside the drive locks, shared by the app and `replica`), and forgotten once it
     says empty (taken out) or loaded. The card shows « Ejected · NAME — still in the drive » (pill
     EJECTED) with **Reload**, the only button that loads it, then reads its name; another volume is
     named and not used. A write or restore asking for exactly the remembered tape (app, CLI, and so
     a future Cockpit job) loads it back and identifies it as always (`TapeLook.prepareForJob`); a
     job for any other tape, or a new tape, is refused without loading it; the scheduler offers an
     ejected drive as where to insert another tape (`Holds.ejected`). CLI: `replica tape load --drive
     N [--tape NAME] [--force]` (with `--tape`, refused unless NAME is the remembered one or
     `--force`; always identified after). docs/bridge.md § 4 (`ejected` drive state), § 6, § 7, § 10.
   - Tests: `TwoDriveVerificationTests` — `ExclusiveClaimVerificationTests` (X1), `HandoverVerificationTests`
     (H1–H3), `SealCheckVerificationTests` (W1–W3 and the last check before the seal: all four
     failed on the code before), `SameNameVerificationTests` (N1, N2), `CompositionReportVerificationTests`
     (C1, resend, restart), `EjectedCartridgeTests` (the probe's answers, looks never load, Reload,
     removal, jobs for the ejected tape and for another one, R1/R2/R4/R5 for option 2, LTFS with and
     without a probe). The simulated drive models the mouth (`Slot.ejected`, `pushIn`, `loads`).
     Self-test: an eject leaves the cartridge in the mouth with Reload offered; a waiting restore
     never loads it; Reload; a restore asking for the ejected tape loads it, restores, ejects.
   - **Unverified, to check on the archive Mac (step 0):** the IOKit probe as a whole (it was only
     run on this Mac, which has no tape drive: it finds none and answers « not ready »); which sense
     a real LTO-8 drive gives for a cartridge in its mouth (assumed 2/04/02, as LTFS's own code reads
     it, or 3A/04); whether drive N of the probe is LTFS's `devname=N` (same IOKit matching and
     order); whether opening a drive for one command ever disturbs Canister's ltfs on the other
     drive or on that one before it is mounted; how long the probe takes.
   **Review of the drive probe and of ejected cartridges** (2026-12-08, same day; fixed, simulated,
   with a fake `ltfs` and fake probe answers — nothing of it tried on a real drive):
   - A probe that cannot open the drive used to count as « no probe », and the look then mounted
     (loading a cartridge someone ejected by the drive's button): on a real Mac a drive another
     program holds answers exactly that (NO_INTERFACE). Now every outcome but a completed TEST UNIT
     READY is `notReady(reason)`: no device, cannot open (with the IOReturn), failed; nil only when
     no probe is configured. `TapeLook.info` throws `notReady` without a mount (Reload included).
     The dead `REPLICA_PROBE_BUSY` path is gone.
   - The probe: 2 s per try (TEST UNIT READY answers in milliseconds; another program cannot open
     the drive meanwhile), a second try only after a unit attention. Sense read by its format
     (fixed 0x70/0x71: bytes 2, 12, 13; descriptor 0x72/0x73: bytes 1–3; `replica_parse_sense`).
     Mapping (SPC-4/SSC-4): GOOD → loaded; 2/3A/00–02 → empty (the remembered name forgotten);
     2/3A/03 « not present – loadable » and 2/3A/04 « not present – medium auxiliary memory
     accessible » → in the mouth (the cartridge memory is readable without loading it, which some
     drives answer for a cartridge in their mouth; the remembered name is kept); 2/04/02 → in the
     mouth; 2/04/01, other 3A/04 qualifiers, 6/xx left after the retry, other keys → not ready, the
     sense named; CHECK CONDITION without sense data (on macOS also a protocol timeout) and any
     other status (BUSY, RESERVATION CONFLICT, a timeout…) → not ready, the status named.
   - Seen: one line per probe sent in the drive's probe log (`probe-drive<n>.log` beside the ltfs
     logs, which every mount starts afresh: drive, rc, SCSI status, sense key/ASC/ASCQ and format,
     tries, the state, ms; a probe held back is written once per reason; kept under 1 MB).
     `replica tape probe --drive N | --all` (all: the drives IOKit lists, none opened to count
     them) prints the same, never mounts or loads, never sends to a drive somebody uses (it says
     why); `--raw` (step 0 only) sends it to a drive AlphaReplica itself has mounted read-only and
     nothing else uses, under an exclusive claim, to see « cannot open » (`LTFSDriver.probeOwnMount`;
     the second review, below), and to no other. `replica tape load` tells « in the
     drive's mouth » from « no probe ».
   - `replica tapes --loaded` goes through `TapeLook` (`TapeLook.seen`): asked first, never loads;
     « ejected (in the drive's mouth): NAME ».
   - `prepareForJob`: not ready refuses the job for now (`TapeError.isNotReady`, nothing loaded);
     the app puts the job back to waiting (`TapeModel.waitAgain`, tried again after 15 s at the
     earliest, the drive looked at soon). Our own claim on the drive (a job that took over a browse
     mount) falls back on what is remembered. Nothing is forgotten here any more: the drivers
     forget the ejected name when a mount has loaded the cartridge (`LTFSDriver` on a successful
     mount, the simulated drive on its load), so a job that fails before its mount leaves the drive
     « ejected », and one that loads another volume leaves the record matching the drive.
   - Tape tools: `LTFSDriver.tapeTools` (ITDT, tapeutil, Quantum xTalk, HPE L&TT, an LTFS tool with
     no drive on its command line such as `ltfs -o device_list`) hold every drive while they run:
     no probe, look, mount or eject (`refuseIfBusy`), the cards show the drives held. The firmware
     sheet's List drives and Update take every drive first (`TapeModel.beginFirmwareUpdate`: the
     scheduler and the drive locks; the card says « Firmware update running »), and
     `replica drive scan|update-firmware` takes every drive's lock.
   - The probe's claim is `claimExclusively` (checked and taken in one step): a claim of ours held
     before means nothing is sent (`heldHere`); a session asking during the probe is refused, not
     nested.
   - `.ejected.json`: read and changed under `flock` on `.ejected.lock` (two processes no longer
     lose each other's entries: lost in 300 of 300 rounds before); a file that cannot be read is
     set aside (`.ejected.json.unreadable-<time>`, said once in the app's log), never read as empty
     and written over; entries carry the drive's serial from macOS's registry (INQUIRY unit serial
     number, `replica_tape_serial`, the drive not opened): an entry whose serial is another drive's
     is ignored, and a renumbered drive keeps its own (keyed by that serial since the second review).
   - Format asks first (`TapeFormatting.format(askFirst:)`, the CLI and the app): a cartridge in
     the mouth is refused « … ejected in the drive's mouth: Reload it first », never loaded; a
     session that already asked passes `askFirst: false`.
   - `tape eject --tape WRONG` on a cartridge already in the mouth: refused when the remembered
     name differs, « its name is unknown » when none is remembered (`TapeEject.alreadyInMouth`;
     LTFS and simulated). A restore's failed unmount is said (`TapeRestore.StillMounted`, or
     `Result.stillMounted` with a warning), the tape is not ejected, and the app keeps the mount
     (Unmount on the card).
   - Composition ledger (bridge v1): `begin` no longer resets `reported` (no second report after
     the planner accepted one); a refusal for good (`CockpitBridge.Refusal.isPermanent`: since the
     second review 400, 404, 409, 410, 422; 401/403 wait for the token) is kept as refused, said at
     once and at each launch, not retried on its own; Track, Pending, JobOutcome and
     Archived decode with defaults for missing keys, a record that cannot be read is left out
     (the file copied aside first), only an unparsable file is set aside; a failed save is said at
     once (`onProblem`).
   - Tests: `ProbeReviewTests` (B, C, D, E, H, sense formats, statuses, the probe log, tape tools,
     format, `tapes --loaded`, eject of another name, a restore's failed unmount),
     `CompositionLedgerReviewTests` (F, refusals, defaults, a failed save). The reviewer's probes
     reproduced B, C, D, E, F and H on 2e65103.
   - **Same name: Cancel, Rename or Merge** (Paul, 2026-12-08, replacing the same day's « stay
     refused »: « Si deux dossiers de même nom sont glissés, demande quoi faire : annuler, renommer
     ou merger »). A folder dropped (or added with *Browse…*) whose name an item already has (NFC,
     case ignored), or that would land on its tape place or around/inside it, opens a sheet naming
     both folders (`SameNameSheet`; the logic in `TapeSameName`, tested as a library):
     - **Cancel**: the new folder is not added.
     - **Rename**: the new item gets another name on the tape, its tape place following it; the folder
       on disk is never renamed. Proposed: its parent's name and its own (…/FILM_B/RUSHES →
       `FILM_B_RUSHES`), then `_2`, `_3`… until free and valid. Checked as typed: one folder name
       (TapePath's rules, no « / », not starting with « . »), free in the list and in active jobs, by
       name and by place. The card shows RENAMED.
     - **Merge** (same name only, both dropped by hand, the listed one not in a job — asked again when
       Merge is answered: an item gone into a job since leaves Cancel and Rename only): the folders
       become one item, one folder on the tape (`Unit.merged`, the engine's `CopyJobSpec.mergedSources`:
       the trees laid one over the other, each file read and hashed from its own folder). A file at
       the same relative path in both is written once if it is the same file — same size and the
       same xxh128, both read in full when Merge is pressed (`TapeMerge.compare`, in the background:
       the question shows a progress line — files looked at, then bytes read of those to read — and
       Stop; it sits over TAPE only, so OFFLOAD and COPY stay usable; answering or dropping the
       question ends the comparison) — and the merge is refused otherwise: different contents or
       size, a file where the other has a folder, two names that are one on the tape (letter case or
       Unicode form: compared scalar by scalar, then `PathCollisions.blocked` on the merged tree),
       one folder inside the other (folders by their on-disk path: a link or another letter case of
       the path is the same folder), both with their own `ascmhl/` history at the top (« both carry
       their own ASC MHL history; one item can only continue one history — Rename instead »). With
       exactly one history, every file it records must be in the merged tree, and the merged tree's
       file must be the one recorded when it comes from the other folder (size, then the history's
       hash): refused otherwise, naming the folder and the path. The refusal lists the first 20 paths
       and how many more; the question stays open for Cancel or Rename.
       At the session's start (`TapeSession.recheckMerged`, in `write` and `writeDuplicate`, after
       the cheap checks, before any drive is touched, stoppable): names, kinds, sizes and the
       history's records looked at again, no file read; an item that no longer merges is refused
       with the list. The bytes are checked by the engine as the item is written: a file at one path
       in several folders is copied from the first and hashed in each other folder at the same time
       (`MergedCopies`, the copy's own algorithm); a copy that differs or cannot be read fails that
       file (« differs between FOLDER_A and FOLDER_B: not archived »), the copy is set aside and the
       item is neither sealed nor catalogued. The engine's own scan decides which paths are shared: a
       file that appeared in another folder after any earlier comparison is caught; two sizes at one
       path, or a file where another folder has a folder, are not written at all. Each shared file is
       read once per folder: the read-back pass does not read again a copy found the same while
       written and unchanged since (size and date, `MergeChecks`); a copy carried from an earlier
       seal is hashed. A file that differs from the one history names the folder it was read from and
       the history's. `CopyResult.sources` names every folder (a certificate's « Source » too). Only
       merged items take this path: a job without `mergedSources` runs as before (the review's
       differential probe of OFFLOAD/COPY scenarios and cross-version resumes against the engine
       before the merge: 0 differences). The card shows MERGED and each folder.
       The catalogue has a row per file of the merged tree with the hashes read from its real source
       file; the MHL generation lists every file and names the folders in its comment (« Merged from
       2 folders: A ; B »); a restore gives back the merged tree. A merged item is one item: the
       planner never splits it (Spread, Duplicate, One drive), its size the merged tree's.
     - Several folders dropped at once are looked at in order: one question per clash, the others
       waiting (« N more folders dropped with it »); a composition used meanwhile drops the folders
       still waiting, said in the log.
     - Cockpit: an item of the composition keeps its name; a dropped folder that clashes with it is
       offered Cancel or Rename only. Two items of one composition with one name stay refused —
       « the planner must give them different names » —, nothing planned.
     - CLI `replica tape write`: a clash is still refused before any drive is touched, the message
       naming `--as NAME` (immediately after a folder: its name on the tape; anywhere else — after
       another option, before any folder, twice — a usage error) and `--merge` (folders of one name
       written as one item, the same conflict rule, compared before the write). Only `tape write`
       takes them: any other command refuses them as unknown options.
     - Tests: `SameNameTests` (rename, suggestion and validation, merge kept once / refused with the
       list / two histories / changed before writing, catalogue rows, MHL comment and restore on the
       simulated library, several folders in order, composition and job clashes, the planner and a
       duplicate write of a merged item, old items and jobs decoding, the CLI's `--as` and `--merge`);
       `MergeReviewTests` (the independent review's probes A–H: one history against the merged tree,
       folders changed after the session's look and caught by the engine, Stop before and during,
       Merge answered after a job took the item, three folders each file from its own, the overlays
       refused, saved jobs and `CopyResult.sources`, NFC/NFD names; the look reading no file; progress
       and stop; the read-back not reading a copy found the same; the CLI's `--as` placement).
       Self-test: three folders « Same » dropped at once — merged, then a differing one refused and
       renamed. Snapshot: `--snapshot-tape-same-name out.png [--refused | --comparing] [--next out2.png]`
       (`--next`: the next question drawn by the same view after Cancel — its own suggested name).
   **Second review of the drive probe** (2026-12-08, same day; fixed, simulated, with a fake `ltfs`
   and fake probe answers — nothing of it tried on a real drive). The reviewer's probes B, C, E, F,
   I, J, K, L and O became tests (`ProbeReview2Tests`).
   - `--raw` (J): it went to any mount of AlphaReplica's, one open for writing included, with no
     claim. Now only to an own mount (AlphaReplica's ltfs on its mount point) that is **read-only**
     and that nothing else of AlphaReplica uses, under an **exclusive claim** taken in one step:
     over the mount's own claim when this driver made it and holds nothing else there
     (`DriveLocks.claimExclusivelyOverOnlyClaim`: a session of this process asking meanwhile is
     refused), else the drive's lock (so never while the app, or any AlphaReplica process, holds the
     drive). From the CLI the app's mount is therefore refused; with nothing mounted, `replica tape
     probe --raw` asks the drive first (only a loaded cartridge, never one in the mouth), mounts it
     read-only under that claim, probes, unmounts (`probeOwnMount(mountFirst:)`).
   - Listing the drives (L): `LTFSDriver.drives()` (`ltfs -o device_list`, which opens every drive)
     is refused, with why (`listingHeldBack`), while a tape tool runs, an LTFS tool holds any drive,
     or any drive's lock is held — by this AlphaReplica (a session, a look, a probe, the firmware
     update, which claims every drive) or another process (`replica drive update-firmware`).
     `preflight` says « Drives: not listed … » instead of « no tape drive answered ». The app does not
     list while a firmware update runs, says why under the drive cards, and disables « Check both
     drives » while a firmware update or a tape tool runs (the process list is read again every 5 s,
     nothing opened, until the tool quits).
   - Eject on a drive that does not answer (O; Paul's decision): refused, « Drive N does not answer:
     Mount it, then Eject » (`TapeError.doesNotAnswer`; CLI exit 1; nothing run, nothing loaded): the
     ejecting mount would load a cartridge left in the mouth. An eject of a tape this driver itself
     mounted is unaffected: after its own mount without the eject option is unmounted the cartridge
     is known loaded (`knownLoaded`, 10 minutes, forgotten at the next mount, an eject, or a probe
     answering empty or « in the mouth »), so a verified restore's eject, and the operator's Mount →
     Unmount → Eject, go on. The app keeps the card as it was after that refusal (Mount stays offered).
   - Tape tools (I): matched on the program each process runs, not on substrings of its line
     (`LTFSDriver.program(of:)`: argv[0], a path with spaces taken as the shortest run of words that
     is an executable file, else that ends in a known tool's name, never over a word starting with
     « / » or « - »; `sudo`, `env`, `nice`, `nohup`, `caffeinate`, `arch`, `time` looked through):
     ltfs, mkltfs, ltfsck, itdt, tapeutil, HPE L&TT, xTalk (or java running it). For ltfs, « no drive
     on its command line » is read from its parsed `-o` options (`device_list`, `devname=`, a help or
     version opens nothing); an mkltfs or ltfsck naming no drive holds every drive too. `busyDrives`
     reads ltfs, mkltfs and ltfsck lines the same way (`vim …/ltfs -o devname=0` is not a mount).
   - `prepareForJob` (C): this driver's own claim lets the remembered name decide only with
     `tookOver: true`, passed by the browse-mount takeover alone (`TapeSession.tookOver`, set by the
     app for the drives it handed over; `TapeRestore.restore(tookOver:)`). Any other claim of this
     driver (a look, a session) is « not ready », refused for now.
   - `.ejected.json` (E): keyed by the drive's serial (`serial:<SN>`) when the registry gives one,
     by number only when not (a renumbering no longer lets drive 0's entry erase drive 1's). Entries
     carry the number and the serial; files written before (keyed by number) are still read, and
     replaced by the serial's key at the drive's next eject.
   - Ledger (F): 401/403 are « not authorised — check the planner token in Settings » (said once),
     held (`Pending.unauthorised`) and sent again once the Cockpit address or token changes
     (`settingsChanged`, picked up by the 30 s report round) or at the next launch; 400, 404, 409,
     410, 422 stay refused for good; any other answer is retried later. A refused (or unauthorised)
     report can be sent again by hand: TAPE › « Reports not taken by Cockpit » › Send again
     (`CompositionLedger.sendAgain`, its tries counted afresh).
   - The probe log (K): trimmed in place at a line's end, under the `flock` every append takes
     (`LTFSDriver.appendTrimmed`): no line cut, none lost to another process appending meanwhile.

**TAPE workspace (Paul, 2026-12-07, from the approved draft).** Laid out like OFFLOAD.
- Left, TO ARCHIVE · FIND & RESTORE: Cockpit's compositions (a COCKPIT pill; a click plans one),
  the films as cards, each with the drive(s) and tape(s) its job or the plan gives it, a drop zone,
  the PLAN (tapes, drive, size, what waits for later). FIND & RESTORE (Paul, 2026-12-08: the folders on the tape, never
  every file loose): the tapes (where each is: a drive, ejected in a drive, its shelf); a tape opens
  like the Finder (path bar, folders with size and file count, then files); a search as you type, on
  every tape or the one opened, shows a matching folder once (its parent leading: FILM_A / RUSHES).
  Tick tapes, folders or files (a folder ticked covers what is inside; above it shows partly);
  *Restore…*: one restore per tape, one after the other, folders read whole with their structure.
  The catalogue's tape list opens a tape here.
- Middle, SESSIONS: One drive · Spread · Duplicate (kept in `settings.tape.writeMode`), one job per
  drive with a lane per film (WRITE / READ-BACK / WRITTEN / QUEUED / SEALED / FAILED, MB/s, bytes),
  phase and time left in the header, the seal line (VERIFIED / NOT SEALED, Label), *Show speed
  chart* per job, the planned sessions as QUEUED rows, a restore's « waiting for the tape » banner
  (Cancel), and the LOG.
- Right, DRIVES · CATALOGUE: a card per drive (`DriveCard`, a pure mapping, tested in
  `DriveCardTests`): the tape, its origin and format date, a capacity bar with the planned part,
  free of total, a state line with a dot (free · not mounted · mounted read-only · mounted
  read-write / writing / verifying · unmounting, LTFS writes its index · asked for a tape · held by
  another program or session · blank · could not be read), and Mount (read-only; Show in Finder)
  or Unmount, Eject (only unmounted and idle; the reason on hover otherwise), Label (or Stop while
  a session writes, Cancel while a job waits), ⋯ (Check the drive, Format…, Erase… — the
  confirmed-name sheet — and, simulated, load a tape). NEXT lists the tapes still to insert;
  *Check both drives*, *Format a tape…*. CATALOGUE: the tapes and the export.
- Top bar: drives, LTFS / SIMULATED, the mode; a LED per drive and « N TAPES NEEDED »; Stop and
  Start. Status bar: drives and busy ones, bytes planned, catalogue tapes, last export.
- Preferences › Tape: the settings, *First drive*, the simulated library's drive count, the
  Canister import (only there) and *Maintenance* (drives macOS sees, firmware, macFUSE, LTFS, ITDT).
- After a restore the tape is ejected; never after a write (Paul's decision 4).
- Not in this step: the bridge v2 client (step 8; a restore job already carries `requestedBy`
  for it) and LTO as a destination in OFFLOAD / COPY.
- Snapshots: `--snapshot out.png --tape --tape-demo spread|duplicate|restore`,
  `--snapshot-tape-states out.png`, `--snapshot-tape-drive out.png [--erase]`.

## 4. Milestones

| | Scope | Done when |
|---|---|---|
| **M1 Engine** ✅ 2026-12-01 | ReplicaHash, ReplicaMHL, ReplicaEngine, CLI `replica copy/verify` | a card copies to 2 drives with full read-back, the ASC reference tool (`ascmhl create`, see `scripts/interop-ascmhl.sh`) re-verifies our MHL and agrees on every hash, and resume after a cable pull is proven by test |
| **M2 Offload app** ✅ 2026-12-01 | cards UI, presets/templates, certificate PDF, eject guard | a DIT offloads a day on set with the app alone |
| **M3 Automation** ✅ 2026-12-01 | watch drives/folders, ReplicaAgent, SMB first-class, notifications | NAVETTE plugged in → sealed on RAID + NAS → ntfy |
| **M4 LTO + bridge** ✅ 2026-12-01 (simulated); first real format + write + bridge report on the archive Mac's LTO-8 drives 2026-12-04 | LTFS phase A, catalogue, Canister importer, spanning, restore, labels, Cockpit bridge | **Canister switched off on the archive Mac** |
| **M5 Reports+** ✅ 2026-12-01 (RAW plugins pending) | picture report, ffprobe metadata, wrap report, RAW plugins | report parity with FoolCat |
| **M6 Cloud** ✅ 2026-12-02 (tested against rclone's local backend; to try on real accounts) | rclone shipped in the app, cloud destinations, parallel upload queue from the sealed copy, read-back seal / provider checksum, accounts, CLI `upload` / `cloud` | a card sealed on the RAID is sealed on Wasabi and Drive while the next card offloads |
| **M7 Two drives + Cockpit control** (decided 2026-12-07, to do: § 3.8) | one session per drive, spread and duplicate writes, restore from a request, bridge version 2 (jobs, state, progress), Canister import moved to Settings | a restore asked in Cockpit lands on the NAS with nobody at the archive Mac's keyboard, and a duplicate write seals two tapes from one read of the source |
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

### 4b-bis. Two-way copy (Paul, 2026-12-23)

`replica sync A B` completes two folders from each other and takes into account names written differently
(typing, punctuation, accents, a year added, `Season N/` or flat). Rules, in docs/sync.md: contents decide
before names; what only looks alike is held for a person; without `--apply`
nothing is written. Code: `ReplicaSync` (`SyncNames`, `SyncPlan`, `SyncRun`), copies by
`ReplicaEngine/VerifiedFileCopy`. No MHL and no journal: a run stopped is simply run again.
Scriptable (Paul): the plan is a JSON document (`SyncDocument`, keys and actions only ever added) that a script
edits and gives back with `--plan`; the schema and the reader are kept the same by a test.
**SYNC, a workspace of its own** (Paul, 2026-12-23: ChronoSync's features, the recognition above, and the option to
reproduce the folders of one side). Replacing and removing only through an archive on the same side (5 versions,
90 days, then deleted), and asking before any removal; mirror and "remove on the other" are chosen in Rules, and a run
by itself stops above 50 removals. `SyncBaseline` is the state after the last sync, per pair of volumes and paths;
`SyncMemory` remembers the folders of a network share (listing them is what takes the time over SMB: docs/sync.md);
`SyncStore` keeps the saved syncs for the app (`SyncModel`) and the command line alike.
`replica sync propose` leaves a plan (`SyncProposal`) in the app, as `replica batch add` does for COPY: a person looks at it
and presses Sync; no script can carry it out from there. Left out, with Paul:
bootable backups, an agent on the other machine. Not built: APFS snapshot of the source (needs an entitlement from
Apple), waking the Mac (administrator: the app gives the `pmset` command).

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
10. **Cockpit is the company's only database and controls AlphaReplica through the bridge**
    (Paul, 2026-12-07): two drives at once (single, spread, duplicate), restores asked from
    Cockpit into a destination set in Cockpit, progress on both sides. AlphaReplica still pulls
    (decision 3), decides what this Mac accepts, and stays usable alone. See § 3.8.

## To do

- **Cloud on real accounts**: everything is tested through rclone's local backend; run a card to Wasabi
  (or another S3), Google Drive (own OAuth client) and an SFTP server before relying on it on set.
  Watch Google's 750 GB/day upload cap and OneDrive's 250 GB file limit.
- **Two uploads to one OAuth account at once** (Drive, OneDrive, Box): each rclone process may refresh the
  token and rewrite the accounts file. Check that rclone keeps it consistent (Box refresh tokens are
  single-use); if not, run uploads to the same OAuth account one after the other.
- **HDE folders** (Create HDE) are copied to the other drives but not yet to the cloud destinations
  (an HDE offload sends its HDE to the clouds like any sealed card).
- **Automatic updates** ✅ 2026-12-02 (Paul): AlphaShared's reviewed updater (public GitHub feed, no token,
  Developer ID + team + notarization + version gate) with AlphaNote's install-location fix, kept in
  `Sources/ReplicaUpdate` until AlphaShared is public (then: depend on the package, same appcast format).
  Never installs while copies, uploads or tape run. Releases: `scripts/release.sh`, see docs/releasing.md.
  First release with it: 0.2.0 (not published yet).
- **Bug reports** ✅ 2026-12-16: Help › Report a Problem… posts to the suite's feedback relay
  (`https://feedback.cobaltfilms.be/api/feedback`, AlphaShared `Services/feedback-worker`), which files a
  **public** issue on github.com/cobaltfilms/AlphaReplica through the GitHub App `cobalt-alpha-feedback`.
  `Sources/ReplicaFeedback` rewrites AlphaShared's FeedbackClient (no package dependency, no token). The
  window says the report is public before it is sent; summary and details are cut to the relay's limits
  (200 / 8000, UTF-16 as the relay counts) and the window says so. Attached on its own: app version, macOS
  version and processor only (no log, volume, card, project name or path). On success the returned page is
  opened only if it is https on github.com; on failure the text is kept, with Copy Report and a prefilled
  GitHub new-issue page (issues@alpha-sub.com is not used: that domain goes away). Tests never reach the
  network (the real transport refuses under XCTest): every POST to the relay opens a public issue. The
  end-to-end check is done once by hand and its issue closed at once.
  Besides the update check (which can be turned off) and a report the operator sends, AlphaReplica makes no
  network call of its own beyond the ones the operator configures (Cockpit, ntfy, webhook, SMB, clouds).
- **Catalogues of tens of millions of files** ✅ 2026-12-16 (Paul: Cockpit's catalogue imported on the
  archive Mac, 19.4 million files on 124 tapes, 8.4 GB: 19 s of spinning wheel at launch, 17 s a search).
  Schema 4: each tape's size and file count live in `tape_totals`, kept by plain SQL triggers (an earlier
  AlphaReplica writing runs them too), counted once when an older catalogue is opened (about 20 s for
  20 million files, in the background in the app); listing the tapes reads 124 rows (15 ms). A `revision`
  per tape grows at every change of a file's tape, path or size. Search: `TapeSearchIndex`, a file beside
  the catalogue (`tapes-search.sqlite`, derived, deleted and rebuilt at will), per tape an FTS5 trigram
  index of its paths in path order and its folders' totals; the app keeps it up to date in the background
  (a tape new or changed since is read again: 4 min for the 19 million files, 4.4 GB), and searches
  through it every tape it has at the catalogue's revision, the others in the catalogue as before
  (`CatalogueSearch`). 0.06–0.3 s across the 124 tapes instead of 13–17 s. Across every tape of a
  catalogue over a million files, one or two characters are not searched (the index needs three). The
  search under way is stopped at the next keystroke (`sqlite3_interrupt`), on connections of its own.
  CLI: `replica catalog index`; `replica catalog search` uses the index when there is one.
- **Cockpit is the reference** ✅ 2026-12-16 (Paul): FIND & RESTORE asks Cockpit for its tapes live
  (docs/bridge.md § 1c: `search`, `folder`, `files?under=`; Cockpit's PR #555) instead of importing a copy
  of its catalogue. A Cockpit without those routes is still imported (§ 1b). Once Cockpit answers live, the
  tapes imported before (origin `cockpit`) leave the local catalogue in the background; a tape this Mac
  wrote or read stays its own and is searched locally. A restore from a Cockpit tape asks Cockpit for the
  files of what is ticked (with their xxh64) when queued and is checked against them; nothing of it is
  written into the catalogue. Code: `ReplicaCockpit/CockpitLive.swift`, `TapeModel+CockpitLive.swift`.
  Open: Cockpit names some volumes after NeoFinder's catalogue (`ARCLTO7_024(ltfs)`, `… !FAIL!`), not the
  LTFS volume name a restore checks in the drive. A restore reads such a tape without "(ltfs)" (Paul, option b);
  other names (`… !FAIL!`, misspelt labels) are still refused by the drive check.
- **Import from other software** (Paul, 2026-12-16, planned): a compatibility layer to import the
  catalogues of other archiving tools and formats (Canister's is the first), to ease the move to
  AlphaReplica for those who have no Cockpit.
