# AlphaReplica ↔ planning tools (Cockpit) — the tape bridge

Optional. AlphaReplica works without it; with it, a planning tool decides *what*
goes on tape and *what* comes back from it, and AlphaReplica writes, verifies,
restores and catalogues.

This document holds two versions of the contract:

- **Version 1** — compositions (§ 12): what AlphaReplica 0.2.x speaks today.
- **Version 2** — a job queue (write on one or two drives, restore, index, eject), state reports and
  progress (§ 2 to § 11). **Designed 2026-12-07, not implemented yet** on either side. The
  product decisions and the implementation plan are in `SPEC.md` § 3.8.

Four rules shape it:

- **AlphaReplica pulls.** It polls the planner every few seconds and POSTs back. The planner
  never connects to the archive machine to command it, and the archive machine opens no port.
  (A planner may still *read* files there by its own means: Cockpit reads the catalogue export
  over SSH, read-only.)
- **The planner asks, the archive machine decides.** Which folders may be read, where restored
  files may land, whether a write starts without a click, never overwriting a file, never writing
  a tape other than the one named: AlphaReplica enforces these whatever a request says (§ 11).
- **Open formats only.** Everything here is plain JSON/JSONL and ASC MHL, so any
  MAM or script can use it, not just Cockpit.
- **A restore needs no catalogue on the archive machine.** The request carries what the planner's
  catalogue knows (tape, paths, sizes, hashes), so tapes written by other tools (Canister) are
  restored the same way.

## 1. Catalogue export (AlphaReplica → anyone)

`replica catalog export <folder>` (and the app, after every tape session) writes:

```
<folder>/tapes.json              [{name, generation, capacity, used, fileCount, origin, location, updated, formatted}]
<folder>/tapes/<TAPE>.jsonl      one line per file:
                                 {"tape","path","size","mtime","xxh64","xxh128"}
<folder>/erased.json             [{name, erased, renamed}]   (from 0.3)
```

- `path` is relative to the tape root, `/`-separated, in Unicode's composed form (NFC, as LTFS
  stores names; from 0.3). A catalogue written before 0.3 (Canister imports and LTFS listings give
  names decomposed) is brought to NFC once when 0.3 opens it, the two rows of one file merged; the
  export is then written again, so a reader may see a tape's paths change form once.
- `origin` is `replica` (written by AlphaReplica) or `canister` (imported).
- `xxh64` is always present for tapes AlphaReplica writes (what Canister-era tools and
  Cockpit's importer read); `xxh128` too. Canister imports carry `xxh64` only.
- The same JSONL is written **on the tape itself** at `AlphaReplica/<TAPE>.jsonl`.

Default export folder on the archive Mac:
`~/Library/Application Support/AlphaReplica/Export/`. Cockpit reads it over SSH,
like it reads Canister's `Catalogs/` and `Media Hash Lists/` today
(`src/lib/canisterSync.ts` → a sibling `replicaSync.ts`). **Cockpit imports it since
2026-12-07** (every five minutes and on demand): tapes of origin `replica` become tapes of its
own catalogue, which is the reference for the company.

`replica tapes --json` replaces `open canister://gettapes?path=…; sleep 4; cat …`:
it answers synchronously with the drives and the preflight checks.

What a reader can rely on (precisions of 2026-12-07, after the review of Cockpit's importer):

- **Only sealed files** are listed: written, read back from the tape and verified (or imported
  from a Canister catalogue). A file being written is not there yet.
- **`fileCount` is the number of lines** of `tapes/<TAPE>.jsonl` and **`used` the sum of their
  `size`**, in bytes. `used` is what the catalogue knows, not the space taken on the tape (LTFS
  keeps its index there, and a tape may hold files AlphaReplica never catalogued). A reader can
  check a `.jsonl` against `tapes.json` with these two numbers.
- **Order of writing**: every `.jsonl` first, each one whole (temporary file, then rename), then
  `tapes.json`. A `.jsonl` that does not match `tapes.json` was read between two writes: read it
  again later.
- **A `.jsonl` that `tapes.json` does not name is stale** (a tape erased or removed from the
  catalogue): ignore it. From 0.3 the export deletes them — except when the catalogue lists no tape
  at all (a new or wrong catalogue must not empty an export folder): it then deletes nothing and
  leaves an existing `tapes.json` and `erased.json` as they are.
- A simulated library (Settings › Tape, `replica --simulated`) has its own catalogue and export,
  inside the library: simulated tapes never appear here.
- **`erased.json`** (from 0.3, review of 2026-12-07): the tapes AlphaReplica erased and formatted
  under another name, which no longer exist: `name`, `erased` (ISO 8601 UTC, to the second) and
  `renamed` (the name the cartridge bears now). A reader drops its own catalogue of such a tape
  (one erased under its own name keeps its name: its `formatted` changes instead). A tape formatted
  again later under an erased name leaves the list. AlphaReplica's Canister import also skips it.
- **`xxh64`**: 16 lowercase hexadecimal digits, the canonical (big-endian) form: what `xxhsum`
  prints and what ASC MHL's `xxh64` element holds. **`xxh128`**: 32 lowercase hexadecimal digits,
  same convention. Both are present for every file AlphaReplica wrote. A file that was on the
  tape before AlphaReplica wrote to it (a Canister import, or the tape's own index read before
  appending, from 0.3) has the hashes its source gave, possibly none: the key is then absent.
- **`size`** is in bytes; **`mtime`** is ISO 8601, UTC, to the second, and absent when unknown.
- **`updated`** is set when the tape is formatted or imported and when a write session on it
  **begins**, not when the session's files are added (they are added once sealed, item by item).
  To decide whether a tape changed, compare `updated`, `fileCount` and `used` together. From 0.3
  it is also set when a session ends and when an index job (§ 7b) records the tape.
- **`formatted`** (optional, from 0.3; Paul, 2026-12-07): when AlphaReplica last formatted or
  erased that tape, ISO 8601 in UTC with `Z`, to the second (`2026-12-07T18:14:19Z`). Absent when
  it does not know: a tape formatted by another tool, or before 0.3. Everything the tape held
  before that date is gone, so a catalogue of it older than `formatted` describes files that no
  longer exist. **The value is stable**: every export gives the same one until the tape is formatted
  or erased again (an index job, § 7b, keeps it). A reader compares it with the last value it saw
  for that tape — a change means the tape was formatted since — never with its own clock.
- **`origin`** of a tape first imported from Canister becomes `replica` as soon as AlphaReplica
  writes to it or indexes it (§ 7b) (from 0.3; before, it stayed `canister` and a reader that skips `canister` tapes
  missed what was appended).
- **A tape AlphaReplica appends to is described whole** (from 0.3): before writing on a non-blank
  tape it has no catalogue for, AlphaReplica reads the tape's file list from its LTFS index
  (names, sizes, dates; no data is read, so no hash) into its catalogue. Its `.jsonl` then lists
  what was there before as well as what it wrote. Every file is listed, hidden ones included, except
  the tape's own index (`AlphaReplica/<TAPE>.jsonl`) and a `<name>.replica-partial` (a file a
  stopped write had not finished: not a file of the tape, the next write of its item replaces it);
  a list that cannot be read whole (a folder that cannot be read, the mount gone) stops the
  session before anything is written.
- `capacity` is the native capacity of the tape's generation in bytes (0 when unknown),
  `generation` is omitted when unknown (never null, § 2), `location` is free text.

How Cockpit takes a tape's catalogue in (Paul, 2026-12-07) — it is **never refused**:

- AlphaReplica's catalogue of the tape holds everything Cockpit's own record of that tape knows:
  it **replaces** Cockpit's.
- Otherwise it **completes** it: the two are merged, and AlphaReplica's line wins for a path both
  have.
- `formatted` is later than Cockpit's last catalogue of that tape: the tape was erased since, and
  AlphaReplica's catalogue **replaces** Cockpit's entirely.

Another reader may follow the same rule; it is why `formatted` exists and why the export aims at
describing each tape whole.

## 1b. Catalogue import (planner → AlphaReplica)

The other way round (Paul, 2026-12-16): the planner's catalogue of its LTO tapes and archive disks,
so AlphaReplica can restore a tape it never wrote nor indexed (a Canister-era tape, a tape another
Mac wrote) from FIND & RESTORE, with the hashes the planner knows. Read-only on the planner's side;
AlphaReplica pulls, with the bridge's address and token (Settings › Tape › Cockpit), when the operator
clicks *Import Cockpit's catalogue* or runs `replica catalog import-cockpit`.

### `GET {base}/api/replica/catalogue`

`Authorization: Bearer <token>`, the bridge's. Any other token: `404` (as the other routes).

```json
{ "volumes": [
  { "name": "ARCLTO8_116", "kind": "lto", "generation": 8, "files": 48211, "bytes": 11234567890123,
    "fingerprint": "48211-11234567890123-2026-09-13", "catalogued": "2026-09-13T00:00:00Z" },
  { "name": "COBALT_22", "kind": "disk", "files": 1520, "bytes": 3900000000000, "fingerprint": "…" }
] }
```

- **`kind`**: `lto` (an LTO cartridge) or `disk` (an archive hard disk). Other media (NAS, cloud…)
  are not listed. A volume the planner retired (lost, corrupted) is not listed.
- **`name`**: the volume's name as the planner knows it — for a tape, its label (`ARCLTO8_116`), the
  LTFS volume name AlphaReplica reads from the drive. Unique in the list.
- `generation`: the LTO generation when known (omitted otherwise, and always for a disk).
- **`files`** is the number of lines `catalogue/files` gives for the volume, **`bytes`** the sum of
  their `size`.
- **`fingerprint`**: opaque, at most 200 characters, and it **changes whenever the volume's file list
  changes** (a new catalogue, hashes added, a file moved). AlphaReplica does not fetch a volume whose
  fingerprint is the one it imported last.
- `catalogued` (optional): when the planner last read the volume's content (ISO 8601 UTC, `Z`). A
  tape AlphaReplica formatted or erased after it is not imported (its files are gone); without it, a
  tape AlphaReplica formatted is not imported at all.
- No `null` anywhere: an unknown value is an omitted key.
- `503` with `Retry-After: <seconds>`: the planner is still counting a volume's lines (Cockpit counts
  them once per new fingerprint, some minutes on its first list). AlphaReplica imports nothing and
  removes nothing then, and says when to try again. A list must never leave a volume out because it
  is not counted yet: AlphaReplica would remove a tape of origin `cockpit` it no longer names.
- `mtime` is omitted when the planner keeps only the day (Cockpit), and `size` when it has only a
  rounded one (NeoFinder's catalogues).

### `GET {base}/api/replica/catalogue/files?volume=<name>[&page=<opaque>]`

```json
{ "volume": "ARCLTO8_116", "fingerprint": "48211-11234567890123-2026-09-13",
  "files": [ { "path": "FILM_A/RUSHES/A001C003.mov", "size": 1234567890, "mtime": "2026-09-12T10:11:12Z",
               "xxh64": "0123456789abcdef" } ],
  "next": "opaque" }
```

- At most 5,000 lines a page; `next` is omitted on the last page. Order is the planner's, stable
  across the pages of one fingerprint.
- **`path`**: relative to the volume root, `/`-separated, in NFC; never empty, no leading `/`, no
  `.` or `..` component, no control character. **Folders are not lines.** A folded image sequence
  (`Plan.[0000-45559].dpx`) is **unfolded**: one line per frame, with its own size and hash.
- `size` in bytes (omitted when unknown: AlphaReplica records 0, as for a Canister catalogue
  without hash lists); `mtime` ISO 8601 UTC; `xxh64` 16 and `xxh128` 32 lowercase hexadecimal digits
  (canonical form, § 1), each omitted when unknown.
- **`xxh64` may come in another form of the same value** (Paul, 2026-12-16): MHL v1 has
  `<xxhash64be>` (canonical) and `<xxhash64>`, which some tools wrote in the other byte order or in
  decimal, and a planner that read Canister's lists may not know which a value came from. It sends
  the value as it has it (Cockpit pads lost leading zeros and turns a decimal value into hex);
  **AlphaReplica compares the three forms of one 64-bit value** (canonical, bytes swapped, decimal:
  `XXH64Forms`) and counts any of them a match.
- The volume's list changed since the first page (another fingerprint): `409`. AlphaReplica starts
  that volume again once, then reports it and goes on with the others. Unknown volume: `404`.
- An import reads every page of every changed volume: the planner allows a few calls a second
  from the bridge token on these two routes.

### What AlphaReplica does with it

- A volume is recorded only once all its pages are read and checked (count and sum against
  `files` and `bytes`, every path valid); a volume that fails is reported and left as it was.
- Tapes become catalogue tapes of origin `cockpit`, disks catalogue volumes of kind `disk`. A
  volume of origin `cockpit` gets exactly the planner's list (earlier rows replaced). **A tape
  AlphaReplica wrote or indexed (origin `replica`) is completed, never changed**: a path it lacks is
  added, a size or hash it lacks is filled in, a row with its own xxh128 is left as it is
  (`keepKnown`, as the Canister import).
- A volume of origin `cockpit` the list no longer names leaves AlphaReplica's catalogue; nothing
  else is ever removed by an import.
- Tapes of origin `cockpit` and disks are **not exported** (§ 1): they are the planner's own.
- A restore from such a tape works as from any other (FIND & RESTORE): read-only, every file
  compared with the hash the planner gave; a file it gave none for is restored, read back from the
  destination, and reported « not verified against the archive ».

## 1c. The planner's catalogue, consulted live (planner → AlphaReplica)

Paul, 2026-12-16: **the planner is the reference**. Importing its catalogue (§ 1b) copied 19.4 million
rows onto the archive Mac, stale as soon as a catalogue changed. AlphaReplica now asks it at the
moment it needs to: FIND & RESTORE searches and browses the planner's volumes through the three calls
below, and a restore fetches the files of what was ticked (with their hashes) when it is queued. Same
address, token, `404` and `429` as § 1b; the volumes are those `catalogue` lists, nothing else.
§ 1b stays for a planner without these routes.

### `GET {base}/api/replica/catalogue/search?q=<text>[&volume=<name>][&limit=<n>]`

```json
{ "hits": [
    { "volume": "ARCLTO8_116", "path": "FILM_A/RUSHES", "folder": true },
    { "volume": "ARCLTO8_116", "path": "FILM_B/A001C003.mov", "folder": false, "size": 1234567890 },
    { "volume": "ARCLTO8_117", "path": "FILM_C/PLAN/Plan_010.[######].dpx", "folder": false, "images": 4560 }
  ],
  "more": false }
```

- The **entries** (folders and files) whose **name** — the last component, not the whole path —
  contains `q`, case not told apart; `q` is 3 to 200 characters (`400` otherwise: the planner's
  index needs three). `volume`: in that volume only (`404` when it is not listed).
- **A folder hit stands for everything it holds**: an entry under a folder already given is not
  given again. A path is given once (a volume with two catalogues, NFC and NFD).
- `path`: as in § 1b (relative, `/`, NFC), except that **a folded image sequence is one entry**
  with its folded name and `images` (the number of frame files on the volume). Its `size`, when
  given, is the sum of its frames.
- `size` (a file): its size in bytes when sure (omitted otherwise). A folder hit has no totals:
  `folder` gives them.
- At most `limit` hits (default 1,000, at most 5,000), volume by volume in the planner's order;
  `more` when there are others. AlphaReplica asks again with a longer text, or within a volume.

### `GET {base}/api/replica/catalogue/folder?volume=<name>[&path=<path>]`

```json
{ "volume": "ARCLTO8_116", "path": "FILM_A",
  "entries": [ { "name": "RUSHES", "folder": true, "files": 4210, "bytes": 987654321000 },
               { "name": "A001C003.mov", "folder": false, "files": 1, "bytes": 1234567890 },
               { "name": "Plan_010.[######].dpx", "folder": false, "files": 4560, "bytes": 45600000000 } ] }
```

- What a folder holds (`path` omitted or empty: the volume root), folders first, then by name.
  `files`: a folder's files at any depth, a sequence's frames, 1 for a file; `bytes` when known.
- A path a search or a listing gave is always accepted back, whatever Unicode form the planner
  stores. `400` for a path that is not valid (§ 1b), `404` for a volume not listed.

### `GET {base}/api/replica/catalogue/files?volume=<name>&under=<path>[&page=<opaque>]`

§ 1b's call, limited to **one entry** a search or a listing gave: a folder (everything it holds,
at any depth), a file, or a folded sequence (its frames). Lines, pages, `409` and hashes exactly as
§ 1b; a page is valid only for the `under` it was given with (`409` otherwise). An entry the volume
no longer has gives no line. `400` for an `under` that is empty or not a valid path.

### What AlphaReplica does with it

**Status (2026-12-16):** Cockpit's side is PR #555 on Cockpit's repository; AlphaReplica's side is
`ReplicaCockpit/CockpitLive.swift` and `TapeModel+CockpitLive.swift`. A planner that answers `catalogue`
but not `folder` (404) is imported with § 1b as before.


- With a planner address set, FIND & RESTORE lists the planner's volumes (`catalogue`) beside its
  own tapes, searches both at each pause of typing (its own catalogue through its search index, the
  planner through `search`), and opens a planner's volume folder by folder (`folder`).
- **Restore**: what is ticked on a planner's volume is fetched with `files?under=` when the restore
  is queued; those lines are what the restore reads from the tape and checks (sizes, xxh64 in its
  three forms). Nothing of it is written into the catalogue.
- The planner unreachable: its volumes say so in FIND & RESTORE; AlphaReplica's own tapes are
  searched and restored as before.
- Tapes imported with § 1b (origin `cockpit`) leave the catalogue once the live calls answer: the
  planner is the reference, and the copy is what made the archive Mac slow.

## 2. Version 2: transport

- Base address `{base}`: `https://` only (plain `http://` is accepted only for `localhost` /
  `127.0.0.1` / `::1`), so the token, the jobs and the file names never cross the network in clear.
- Every call carries `Authorization: Bearer <token>`. AlphaReplica keeps the token in the
  keychain. Without a valid token a planner answers 401, or 404 if it prefers to hide the routes
  (Cockpit does).
- Bodies are JSON, UTF-8. Dates are ISO 8601 in UTC, with or without fractional seconds. Sizes
  are bytes, as JSON integers. Unknown keys are ignored on both sides; an unknown `phase` or
  `code` is treated as "running" / "failed for another reason".
- **Omitted, never null.** An optional key is either omitted or carries a value of its type;
  AlphaReplica never sends `null` (nor writes it in the export, § 1). A planner reads `null`, a
  negative number or a fraction where a count is expected as absent (it may round a fraction
  instead), and never refuses a body for it. AlphaReplica likewise reads a planner's `null` as
  absent (§ 6's `"next": null` ends the list).
- AlphaReplica follows no redirect on these calls (a 3xx is an error: a login page in front of
  the planner must not receive the token).
- An error answer is `{ "error": "<code>", "message": "<for a human>" }`.

| Status | Meaning | AlphaReplica then |
|---|---|---|
| 200 | accepted | |
| 400 | body not understood | logs it, does not send the same body again |
| 401 / 404 | no or wrong token; unknown job | shows it under the bridge settings; drops an unknown job |
| 409 | the job is held under another claim | drops its claim, never starts the job |
| 410 | the job was cancelled or is closed | stops it if it can (§ 9), drops it |
| 413 | body too large | logs it (a bug: limits are in § 11) |
| 429 | slow down, with `Retry-After` | waits that long |
| 5xx, no answer | planner unreachable | goes on working, tries again (§ 8) |

Four routes, all under `{base}/api/replica/`:

| Route | Who speaks | What |
|---|---|---|
| `POST sync` | AlphaReplica, every few seconds | its state and its jobs' progress; the answer is the queue |
| `POST jobs/{id}/claim` | AlphaReplica | takes a job; the answer is the whole job |
| `GET jobs/{id}/files` | AlphaReplica | the file list of a large restore, in pages |
| `POST jobs/{id}/result` | AlphaReplica | what was done, per tape or per file |

### The calls in detail

Settled 2026-12-07 with Cockpit's implementation of version 2 (each rule says what a planner
may also accept, so both sides stay compatible).

- **Claim** — `POST jobs/{id}/claim` with
  `{ "claim": "<claim id>", "agent": { "id": "…", "name": "…", "version": "…" } }`.
  The claim id is chosen by AlphaReplica, 1 to 64 characters among `A–Z a–z 0–9 - _` (it sends a
  UUID) and kept for the life of the job, across restarts. AlphaReplica always sends `agent`; a
  planner accepts a claim without it. The answer is the whole job (§ 5 to § 7b) with
  `"claim"` and `"leaseSeconds"`; a planner that leaves `leaseSeconds` out of it lets AlphaReplica
  use the last `sync` answer's (AlphaReplica always syncs before it claims), else 120.
- **The claim on `GET jobs/{id}/files`** — AlphaReplica sends it in the header
  `X-Replica-Claim: <claim id>`; a planner may also accept `?claim=`. A planner answers 409 when the
  claim named is not the one holding the job, and may serve a call that names none as long as the
  job is held. A job not held (still queued) is answered 409, a cancelled or closed one 410.
  AlphaReplica asks for pages only once it holds the job.
- **`seq`** — one counter per job on AlphaReplica's side, raised for every new state sent by `sync`
  and for every result, so a result's `seq` is always above the states before it. AlphaReplica
  keeps each job's `seq` on disk with its claim, so it never goes back after a restart. A planner
  may keep the last `seq` of states and of results apart (Cockpit does): each channel only ever
  moves forward. A state, or a result that is not final, with a `seq` older than the last one
  received **renews the lease** of its job (it proves the claim is alive) **and changes nothing
  else**. A **final** result is still applied, while the job is open, even when its `seq` is not
  above the last one received: only states and non-final results with an older `seq` are ignored.
- **`final`** — a write sends a result when each tape's part is over (`"final": false`) and at the
  end (`true`). A restore, an index and an eject send only their final result (their progress
  goes by `sync`); a planner treats a result without `final` as final, and may still accept
  `"final": false` from them as progress. In a result that is not final, the top-level `failed` is
  empty and means nothing yet: an item not sealed on one tape may still be sealed on another before
  the end. Only the final result's `failed` counts.
- **`stop`** — `cancelled` for a job cancelled at the planner (§ 9). A job closed there for
  another reason (a person closed a silent job, the planner lost it) is listed `unknown`.
  `not_yours`: the job is held under another claim, or not held by this claim at all (still
  queued, or never claimed by it); AlphaReplica drops it, and claims it again if it still wants it.
  Not `not_yours`: a job back in `queued` whose last claim is the one reporting it (its lease ran
  out before it started) is given back to that claim (§ 3).
  For every reason AlphaReplica stops the job if it runs (as § 9 says for a cancellation), drops
  it, and still sends its final result once, which the planner may answer 410 and keep in its log.
- **`recheck`** — one counter per agent, sent in that agent's `sync` answer. When somebody says
  "the tape is in" without saying where, the planner may raise it on every agent.
- **Text over its limit** (§ 11) — free text (`name`, `author`, `message`, `notes`, a file's
  `message`) is cut to its limit by whoever receives it, never refused. Identifiers, paths and tape
  names over their limit are not cut: a job carrying one is `refused` (`invalid`), a body carrying
  one is answered 400.
- **Job ids** — unique for ever at a planner within version 2. A planner may give a version 2 job
  the id the same work had as a version 1 composition (Cockpit uses its batch id for both):
  AlphaReplica keeps the two versions' ids apart.

## 3. Jobs

A job is one thing to do with tapes. The planner creates it; it never changes afterwards (to
change it: cancel it and create another).

```json
{ "id": "7d1c0c1e-2b0a-4f5e-9a57-0d6d3c1b2a10",
  "kind": "restore",
  "name": "Projet Exemple · MASTER",
  "author": "Alex",
  "created": "2026-12-07T15:02:11Z" }
```

- `id`: 1 to 64 characters among `A–Z a–z 0–9 - _`, unique for ever at that planner.
- `kind`: `write` (§ 5), `restore` (§ 6), `eject` (§ 7) or `index` (§ 7b). A kind AlphaReplica
  does not know is never claimed.
- `author` and `created` come with every job, whatever its kind; the job returned by the claim
  carries the same `author`, `created`, `expires` and `agent` as its queue header (§ 6).
- `name`, `author`: shown to the operator, as plain text.
- `expires` (optional date): the planner drops the job from the queue after it, and AlphaReplica
  does not start it past it.
- `agent` (optional): the `agent.id` of the only AlphaReplica that should take it (a site with
  several archive machines); the planner then lists it to that one only.

### Life of a job

```
            claim                first phase past waiting          final result
queued ───────────────▶ held ───────────────────────────▶ running ─────────────▶ done | partial | failed
   ▲                     │                                                        cancelled | refused
   └─────────────────────┘
     lease ran out before the job started
```

- **Claim.** AlphaReplica takes a job with `POST jobs/{id}/claim` and a claim id it chose. The
  planner gives the job to one claim only, with a **lease** (`leaseSeconds`, 120 suggested). Every
  `sync` that reports the job under its claim renews the lease.
- **A job starts only under a live lease.** AlphaReplica touches a drive for a job only if a
  `sync` or the claim confirmed its lease less than `leaseSeconds` ago. So a job never runs on two
  machines, and a job the planner cancelled or gave to someone else is not started.
- **Once started, a job runs to its end** whatever happens to the link (§ 8). Its result is kept
  on disk and sent until the planner answers.
- **When a lease runs out** (planner side): a job that had not started (phase `queued` or
  `waiting_…`) goes back to `queued`, and anyone may claim it. A job that had started stays with
  its claim, marked as silent; only a person at the planner puts it back in the queue or closes
  it, and a late result under its claim is still accepted.
- **Restart.** AlphaReplica keeps its claims on disk. After a restart it claims again with the
  same claim id (the planner answers 200 again) and takes the job up where it is safe: a restore
  starts over (files already restored are recognised and skipped, § 6); a write waits for the
  operator again unless automatic start is allowed, then goes on (what is sealed is not written
  again, what is on the tape unverified is read back, not rewritten).
  A job that went back to `queued` while its claim was still alive (its lease ran out before it
  started, § above) is given back to that claim when AlphaReplica reports it in `sync` before
  anyone else claims it: AlphaReplica need not claim it again, but may (the planner answers 200).
- **One runner per machine.** Only one AlphaReplica process on a machine runs the bridge (a lock
  file); a second one (the command line beside the app) says so and stays out.

### Operator confirmation

- **A restore starts on its own** once its tape is in an available drive. It reads the tape
  through a read-only mount (§ 10: LTFS may still complete its index), writes only under the folders this Mac allows (§ 6), never replaces
  a file, and the person who asked is the one inserting the tape; nobody may be sitting at the
  archive Mac.
- **A write waits for a click in AlphaReplica** (phase `waiting_for_operator`): the operator sees
  each item's source folder, tape and tape path, then presses Start. A tape cannot be un-written
  (LTFS does not give space back), and a new tape gets formatted. A preference, *Start writes
  from Cockpit without asking* (off by default), removes the click for a job that leaves nothing
  to decide: every tape named and, in `spread`, every item assigned to its tape; it also requires
  a non-empty *Archive only from* list (§ 11). The check that the loaded tape is the one named
  stays in every case.
- **An eject starts on its own** (§ 7), and so does **an index** (§ 7b): it only reads the tape,
  through a read-only mount, and writes nothing but AlphaReplica's catalogue and its export (LTFS
  itself may complete its own index on the tape at mount or unmount: § 10, "read-only").
- The operator can always stop a job in AlphaReplica, decline a write (result `refused`, code
  `declined_by_operator`), and switch *Accept jobs from Cockpit* off (AlphaReplica then reports
  `"accepting": false` and claims nothing).

## 4. `POST {base}/api/replica/sync` — state, progress, queue

Sent every `poll` seconds: 5 while a job is held, 15 when idle (the planner may ask for another
pace, 2 to 60). It is the heartbeat, the state report and the progress report at once, and its
answer is the queue. Each call carries the **present state**, not a history: a call that is lost
costs nothing, the next one says where things are.

```json
{ "contract": 2,
  "agent": { "id": "0b6f4c1e-8a57-4c0e-b1a2-5d1f0e6c9a01", "name": "Archive Mac",
             "version": "0.3.0", "started": "2026-12-07T08:00:02Z" },
  "accepting": true,
  "settings": { "autoStartWrites": false,
                "archiveRoots": ["/Volumes/NAS_A"],
                "restoreRoots": ["/Volumes/NAS_A/FROM_TAPE"] },
  "drives": [
    { "id": "0", "model": "QUANTUM ULTRIUM-HH8", "serial": "HU1234ABCD", "generation": 8,
      "state": "in_use", "job": "5e0d…", "mount": "rw",
      "tape": { "name": "ARCLTO8_117", "freeBytes": 5200000000000, "readAt": "2026-12-07T14:10:40Z" } },
    { "id": "1", "model": "QUANTUM ULTRIUM-HH8", "serial": "HU1234ABCE", "generation": 8,
      "state": "idle", "mount": "none",
      "tape": { "name": "ARCLTO8_090", "freeBytes": 310000000000, "readAt": "2026-12-07T09:31:05Z" } } ],
  "jobs": [
    { "id": "7d1c0c1e-2b0a-4f5e-9a57-0d6d3c1b2a10", "claim": "f3b1a2c4-…", "seq": 12,
      "phase": "waiting_for_tape",
      "message": "Drive 1 holds ARCLTO8_090: take it out and insert ARCLTO8_117.",
      "waiting": { "for": "tape",
                   "tapes": [ { "tape": "ARCLTO8_117", "drive": "1", "action": "replace",
                                "holds": "ARCLTO8_090", "canEject": true } ] } } ] }
```

**`agent`** — `id` is a random identifier made at first launch (the same after a restart);
`name` is what the operator typed; `version` is AlphaReplica's.

**`settings`** — what the planner needs to warn before a job is refused: whether writes start
alone, and the two allow-lists (§ 11).

**`drives`** — one entry per drive LTFS lists.

| `state` | Meaning |
|---|---|
| `empty` | no tape in it |
| `idle` | a tape is in it (or a blank one: `"tape": { "blank": true }`), nothing uses it |
| `ejected` | AlphaReplica ejected its tape and the cartridge is still in the drive's mouth, unloaded: `"tape": { "name": "ARCLTO8_117" }` is the name it had (`ejectedAt`: when), absent if it was blank. Nothing loads it again on its own; a job asking for exactly that tape does (§ 10) |
| `in_use` | an AlphaReplica job uses it: `job`, and `mount` is `ro` or `rw` |
| `busy` | another program has it mounted: `"owner": "Canister"` (or `another program`), with the tape that program names. AlphaReplica does not open it |
| `unknown` | not looked at yet, could not be read, or the drive did not say what it holds (the probe could not open it, it did not answer, a tape tool such as ITDT runs): `message`. Nothing is mounted or loaded to find out |

`tape.name` is the LTFS volume name; `freeBytes`, `volumeUUID` and `readAt` (when AlphaReplica
last identified the tape) are given when known. `generation` is the drive's (an LTO-8 drive reads
LTO-7 and LTO-8 tapes, nothing older: the planner can say so before asking for a tape).
What a drive holds is what AlphaReplica saw at `readAt`; before any use the tape is identified
again (§ 10).

**`jobs`** — one entry per job this AlphaReplica holds.

| Key | |
|---|---|
| `id`, `claim` | the job and the claim it is held under |
| `seq` | grows with every new state of the job; the planner ignores a state older than the one it has |
| `phase` | see below |
| `message` | one English sentence for a person, ≤ 500 characters |
| `waiting` | present in the `waiting_…` phases, so a planner can say it in its own language |
| `fraction` | 0 to 1, the whole job (what AlphaReplica's own bar shows) |
| `bytesDone`, `bytesTotal`, `filesDone`, `filesTotal` | within the **current phase** |
| `bytesPerSecond`, `secondsLeft` | over the last half-minute; absent while nothing moves |
| `currentFile` | path being written or read, ≤ 1024 characters |
| `lanes` | one per drive at work (two in `spread` and `duplicate`): `drive`, `tape`, `phase`, `item`, `bytesDone`, `bytesTotal`, `bytesPerSecond` |
| `notes` | optional, ≤ 20 lines of ≤ 300 characters: `{ "n": 41, "at": "…", "level": "info|warning|error", "text": "…" }`; `n` grows, the planner keeps each `n` once |

| `phase` | |
|---|---|
| `queued` | held, behind this AlphaReplica's other jobs |
| `waiting_for_operator` | a write waits for Start in AlphaReplica: `"waiting": { "for": "operator" }` |
| `waiting_for_drive` | every drive is taken: `"waiting": { "for": "drive", "drives": [ { "drive": "0", "job": "5e0d…", "secondsLeft": 5400 }, { "drive": "1", "owner": "Canister" } ] }` |
| `waiting_for_tape` | `"waiting": { "for": "tape", "tapes": [ … ] }`, one entry per tape still missing: `tape`, the `drive` proposed, `action` `insert` (the drive is empty) or `replace` (it holds `holds`; `canEject` says whether an eject job would be accepted), and `"blank": true` when a new tape is expected there |
| `mounting`, `formatting` | the tape is identified and mounted; a blank one is formatted first |
| `writing`, `reading_back` | a write: every item written, then everything read back from the tape |
| `restoring`, `verifying` | a restore: read from the tape and checked against the expected hashes, then read back from the destination |
| `indexing`, `hashing` | an index (§ 7b): the file list read from the tape (`filesDone` counts the files listed), then, with `hash`, every file read (`bytesDone` / `bytesTotal`, `filesDone` / `filesTotal`) |
| `sealing` | MHL, tape index, catalogue |
| `done`, `partial`, `failed`, `cancelled`, `refused` | over: the result (§ 5 to § 7) says the rest |

The answer:

```json
{ "contract": 2,
  "time": "2026-12-07T15:04:05Z",
  "poll": 5,
  "leaseSeconds": 120,
  "jobs": [
    { "id": "7d1c0c1e-2b0a-4f5e-9a57-0d6d3c1b2a10", "kind": "restore", "state": "held", "claim": "f3b1a2c4-…" },
    { "id": "a41f…", "kind": "write", "state": "queued", "name": "Copy 012 · 2 items",
      "author": "Alex", "created": "2026-12-07T15:03:50Z" } ],
  "stop": [ { "id": "5e0d…", "reason": "cancelled" } ],
  "recheck": 7 }
```

- `jobs`: the jobs this AlphaReplica holds as the planner sees them (`held`, with the claim), then
  the jobs it may claim (`queued`), oldest first, 50 at most. Headers only: the job itself comes
  with the claim.
- `stop`: jobs AlphaReplica reported and must give up: `cancelled` (§ 9), `not_yours` (held under
  another claim, or not held by this claim at all: still queued, or never claimed by it —
  AlphaReplica drops it and claims it again if it still wants it; a queued job whose last claim is
  the reporting one is given back to it instead, § 3), `unknown`.
- `recheck`: a number the planner raises when somebody says "the tape is in". When it changes,
  AlphaReplica looks at its idle drives again at once (§ 10).
- A 200 answer acknowledges everything the request carried (states and notes) and renews the
  lease of every job reported under its live claim. AlphaReplica counts leases in seconds from the
  answer, never from `time`, so the two clocks need not agree.
- A job the planner lists as `held` by this AlphaReplica that it does not know (its own state was
  lost) is closed by a result `failed`, code `agent_lost_state`.

## 5. Write jobs

```json
{ "id": "a41f…", "kind": "write", "mode": "duplicate",
  "name": "Copy 012 · 2 items", "author": "Alex", "created": "2026-12-07T15:03:50Z",
  "generation": 8,
  "items": [
    { "name": "Projet Exemple", "path": "/Volumes/NAS_A/PEX", "bytes": 6800000000000, "pathOnTape": "ProjetExemple" },
    { "name": "Second Projet",  "path": "/Volumes/NAS_A/SECOND", "bytes": 2400000000000 } ],
  "tapes": [ { "tape": "ARCLTO8_117" }, { "tape": "ARCLTO8_118" } ],
  "formatBlank": true,
  "eject": false }
```

A planner that does not plan tapes itself sends `"mode": "single", "tapes": [], "formatBlank": false,
"eject": false` (Cockpit's batches today): AlphaReplica then fills the tape in the drive and asks
for new ones as its TAPE pane does, and such a job always waits for the operator's click (§ 3:
automatic start needs every tape named).

Items are what version 1 called a composition's items, with the same rules:

- `name` is unique in the job; results name items by it.
- `path` is absolute **as seen from the archive machine**, without `.` or `..`.
  When the archive Mac lists folders under Settings (⌘,) › Tape › *Archive only from*,
  an item outside them is refused. An empty list accepts any folder, but such a job always
  waits for the operator's click (§ 3).
- `pathOnTape` is optional (defaults to the folder name). It is a plain relative path:
  folder names separated by `/`, no leading `/`, no empty, `.` or `..` component, no
  control character, and not `AlphaReplica` itself (whatever the case: AlphaReplica keeps the tape's
  own index there; `AlphaReplica/something` is fine). It is checked again when the tape is mounted
  and must stay inside it, through no link that leads outside or nowhere.
- One invalid item refuses the whole job (result `refused`, with each problem).
- An item is never split across tapes.

`mode` says how tapes and drives are used (absent: `single`).

| `mode` | `tapes` | What happens |
|---|---|---|
| `single` | none or one | every item on one tape after the other, as in version 1. Without a tape, AlphaReplica plans (fills the loaded tape, then new ones) and the operator always confirms |
| `spread` | two or more, each with its own `items` (names), or without | the items are split across the tapes and **two drives write at the same time**, each its own tape: faster, one copy of each item |
| `duplicate` | exactly two, without `items` | **every item on both tapes.** The source is read once and written to both drives in step, as OFFLOAD writes several disks; both tapes are then read back |

Who splits in `spread`: **the planner may, AlphaReplica does the rest.** When every tape lists
its `items`, AlphaReplica follows that exactly and only checks it (each item on one tape, real
free space at mount). When no tape lists items, AlphaReplica assigns them, balancing the bytes
between the drives so both finish together (not filling the first tape first), and the operator
sees the plan before starting. Cockpit assigns: its composer shows people what goes where before
they launch, and it knows what each tape already holds.

Tapes:

- A tape is used only if the LTFS volume in the drive bears **exactly** the name asked, whichever
  drive it was put in. AlphaReplica never writes on another tape, and never erases one.
- `formatBlank: true` lets AlphaReplica format a **blank** tape under the name asked (LTFS,
  as its TAPE pane does). A blank tape has no name: it gets the name of the tape awaited in the
  drive it was put in (the waiting message says which tape goes in which drive). Without
  `formatBlank`, a blank tape is not the tape asked.
- Before anything is written on a tape, the items meant for it are compared with its real free
  space, read from the mounted tape. Too big: nothing is written on that tape (`no_space`).
- A non-blank tape AlphaReplica has no catalogue for (written by another tool) has its file list
  read from its LTFS index first, so the export (§ 1) goes on describing the whole tape. When that
  list cannot be read whole, nothing is written (`failed`).
- **The tape is checked while it is written**: before each item, before each item is sealed and
  about every second while writing (and at the first chunk of each item), the tape must still be
  mounted, for writing, and be the volume named. The check before an item or a seal is the full
  one (statfs and the volume name: on LTFS a statfs is a command to the drive); the one every
  second asks the drive nothing (the mount root is still the device mounted there, and the
  volume name, which LTFS answers from memory). A check that fails is tried twice more, half a
  second apart; when it still fails (unmounted, ejected, another tape), the session stops at once
  with that reason, even if a later check would pass: nothing more is written, every item not
  sealed by then fails with the reason, and the tape's own index is not written. What a write put
  in the mount point after the tape went away (on the archive Mac's own disk) is named in the
  result and never deleted; AlphaReplica mounts no tape over it until somebody moves it away.
- A tape LTFS mounts read-only though it was asked for writing is refused with LTFS's own
  reason: write-protected cartridge, tape full, or a generation the drive only reads.
- Formatting a blank tape reads the drive again right before `mkltfs`, under the drive's lock:
  a tape that is no longer blank is not formatted.
- `spread`: each tape's batch starts as soon as its tape is in a free drive, and they need not
  start together. With one free drive the batches follow one another.
- `duplicate`: the job starts only when **both** tapes are loaded, are the ones named and have
  room for everything. It never turns into a single copy at the start. Once writing, **a drive
  that fails does not stop the other**: the healthy tape is finished, read back and sealed, and
  the result says which items are missing on the other one. The planner then asks for them with a
  `single` job, from the source, which it must therefore keep until both tapes hold the item.
  The two drives move at the pace of the slower one at each moment.
- `eject: true`: each tape is ejected once its part is over.

### Result

`POST {base}/api/replica/jobs/{id}/result`. A superset of version 1's `archived` body, so the
same handler can read both. Sent when a tape's part is over (`"final": false`) and when the job
is over (`"final": true`); each one repeats everything known so far.

```json
{ "claim": "c2d9…", "seq": 340, "final": true, "state": "partial",
  "tapes": [
    { "tape": "ARCLTO8_117", "drive": "0", "volumeUUID": "0f1e2d3c-…", "formattedByJob": false,
      "items": ["Projet Exemple", "Second Projet"],
      "failed": [],
      "files": 31044, "bytes": 9200000000000, "freeBytes": 2100000000000,
      "writeSeconds": 36800, "readBackSeconds": 31200 },
    { "tape": "ARCLTO8_118", "drive": "1", "volumeUUID": "9a8b7c6d-…", "formattedByJob": true,
      "items": ["Projet Exemple"],
      "failed": [ { "name": "Second Projet", "code": "write_error",
                    "message": "write failed at byte 1048576000 of SECOND/A003/A003C012.mov: Input/output error",
                    "onTape": "unverified" } ] } ],
  "failed": [] }
```

- `tapes[].items`: the items **sealed** on that tape: written, read back from the tape, their
  ASC MHL written in the item's folder, their files in the catalogue (version 1's meaning).
- `tapes[].failed`: what that tape does not hold, with a `code`: `source_missing`, `no_space`,
  `wrong_tape`, `mount_failed`, `write_error`, `read_back_mismatch`, `source_changed`,
  `drive_failed`, `cancelled`. `onTape` says what was left there: `nothing`, or `unverified`
  (files written but not proven; asked again on the same tape, they are read back, not rewritten).
  Nothing unverified is ever listed as sealed.
- `tapes[].formattedByJob`: the tape was blank and this job formatted it (the date then shows as
  `formatted` in `tapes.json`, § 1).
- top-level `failed`: the names sealed on **no** tape (version 1's meaning).
- Every `tapes[]` entry names its tape. The items of a drive that never identified its tape go to
  the top-level `failed`, with the reason in `message`. A planner ignores a part whose `tape` is
  empty or not a valid name (§ 11); its items then count as not sealed.
- `state`: `done` (every item sealed on every tape it was meant for), `partial` (some), `failed`
  (none), `cancelled`, `refused` (nothing was touched: `code`, `message`, and `problems`: one
  `{ "item", "code", "message" }` per refusal; codes `invalid`, `invalid_path`,
  `source_not_allowed`, `too_large`, `expired`, `declined_by_operator`).
- Answers: 200 `{ "ok": true }`; 409 another claim holds the job; 410 the job is closed. A late
  result after a cancellation is kept in the planner's log; the items it lists as sealed may still
  be recorded as on their tape (they are); nothing else changes. The same result sent twice is
  answered 200 twice; a non-final result whose `seq` is older than the last one received is
  ignored, a final one is applied while the job is open (§ 2, `seq`).

The planner then reads the new catalogue from the export (§ 1) as usual.

## 6. Restore jobs

```json
{ "id": "7d1c0c1e-2b0a-4f5e-9a57-0d6d3c1b2a10", "kind": "restore",
  "name": "Projet Exemple · MASTER", "author": "Alex", "created": "2026-12-07T15:02:11Z",
  "expires": "2026-12-08T15:02:11Z", "agent": "0b6f4c1e-8a57-4c0e-b1a2-5d1f0e6c9a01",
  "tape": "ARCLTO8_117",
  "destination": "/Volumes/NAS_A/FROM_TAPE",
  "folder": "ARCLTO8_117",
  "selection": ["ProjetExemple/MASTER"],
  "fileCount": 2, "bytes": 81240001234,
  "files": [
    { "path": "ProjetExemple/MASTER/film.mov", "size": 81234567890, "mtime": "2026-11-02T10:11:12Z",
      "xxh64": "0f3a9c2e77b1d045", "xxh128": "5b1c0e9d4a3f2b6c7d8e9f0a1b2c3d4e" },
    { "path": "ProjetExemple/MASTER/film.wav", "size": 5433344, "xxh64": "91bc03de5f6a7b88" } ],
  "eject": true }
```

- The job returned by the claim carries the same `author`, `created`, `expires` and `agent` as
  its queue header (§ 3), whatever its kind.
- **One job, one tape.** A selection that spans tapes is one job per tape; the planner groups
  them for its users.
- **`files` is the whole request**: every file to restore, with what the planner's catalogue
  knows about it. A folder the user picked is expanded by the planner into its files. `path` is
  relative to the tape root, a plain relative path like `pathOnTape`. `size`, `mtime`, `xxh64`
  and `xxh128` are each optional: a Canister-era tape gives `xxh64` only, an older one sometimes
  nothing. Hashes are written as in § 1. Paths are compared with the tape's after Unicode
  normalisation (NFC), otherwise exactly.
- Up to 2,000 files travel in the job. Beyond, the job gives `fileCount` and `bytes` only and
  AlphaReplica reads the list in pages, before asking for the tape:
  `GET {base}/api/replica/jobs/{id}/files` → `{ "files": [ … up to 5,000 … ], "next": "opaque" }`,
  then `…/files?after=opaque`, until `"next": null`. At most 500,000 files per job.
- `selection` (optional) is what the user picked, for display.
- A file whose path a request cannot carry under the rules above (a name with a control
  character, or a `/` inside one name, as some Canister-era catalogues hold) is left out of the
  request by the planner, which tells its user how many were left out; AlphaReplica restores the
  rest. AlphaReplica, for its part, refuses the whole job when a listed path breaks the rules
  (`invalid_path`).
- A planner may refuse a restore before queueing it when the agent's last `sync` is older than
  120 s, when it reports `"accepting": false`, or when the destination is not inside the
  `restoreRoots` it reported (Cockpit does all three); AlphaReplica checks the destination again in
  any case.
- AlphaReplica restores **the files listed and nothing else**, even when the tape holds more
  under the same folder.

### Where it lands

`<destination>/<folder>/<path on tape>`; `folder` defaults to the tape's name:
`/Volumes/NAS_A/FROM_TAPE/ARCLTO8_117/ProjetExemple/MASTER/film.mov`.

- `destination` is **the planner's setting** (at Cockpit: Administration), not AlphaReplica's.
  AlphaReplica only decides whether this Mac accepts it: it must be absolute, without `.` or `..`,
  **already exist** (AlphaReplica creates what is below it, never the folder itself), and lie
  inside one of Settings › Tape › *Restore only into*, links resolved. **When that list is empty,
  a restore asked through the bridge is refused** (`no_restore_roots`): a request must never
  choose by itself where this Mac writes. A destination under `/Volumes/` must be on a mounted
  volume, not on a folder of that name left on the startup disk while the share was away.
- `folder` is a plain relative path. Why the tape's name by default, rather than a folder per
  request: the same request sent or resumed twice completes the same folder instead of copying
  terabytes again; a file sits where the catalogue says, and a folder restored in two requests is
  whole; the same folder name on two tapes (a film updated on a later tape) never mixes. A planner
  that wants a folder per request sends its own `folder`.

### What AlphaReplica does

1. **Before asking for the tape**: the checks above, every path, and the free space at the
   destination. A request that cannot succeed is answered `refused` at once; nobody fetches a
   tape for nothing.
2. **The tape**: found in an idle drive or asked for (§ 10), identified by name, mounted
   **read-only** (no file written; LTFS may still complete its own index, § 10 — only the
   write-protect tab guarantees nothing is written).
3. **Files already there**: a file that exists at its destination with the expected size and the
   expected hash is `skipped_identical`, and is not read from the tape. Any other file in the way
   is **left untouched** and the file fails (`exists_different`). Nothing is ever replaced or
   renamed aside.
4. **Restoring**: the files are read in the order they lie on the tape. Each one is written under
   a temporary name, hashed while it is read, and gets its final name **only if what was read
   from the tape matches the expected hashes** (it is read from the tape a second time before
   giving up: `hash_mismatch`). A file the request gives no hash for is restored and reported
   `restored_unverified`. Only plain files are restored: a link on the tape is neither followed
   nor recreated.
5. **Verifying**: every restored file is read back from the destination and compared with what
   was read from the tape; one that differs is copied again once.
6. When every file of the job is verified, an ASC MHL generation listing them is written in
   `<destination>/<folder>/ascmhl/`. The tape is unmounted.
7. **Eject only after success** (Paul, 2026-12-08). With `eject` true, the tape is ejected only
   when the restore is `done` and verified: one more read-only mount with LTFS's eject option
   (the restore's own mount never carries it), then the drive is asked — without loading anything,
   § 10 — whether the cartridge came out. **After a failure, or a restore not verified, the tape
   stays loaded in the drive** (unmounted), so it can be tried again at once, and the drive is
   reported `idle` with that tape. A restore whose mount cannot be unmounted says so in its result
   and the drive stays `in_use` with `mount: "ro"` until it is unmounted; it is not ejected.
   A restore asking for a drive that does not say what it holds (§ 10) is not started: it waits,
   and is tried again once the drive answers; nothing is loaded meanwhile.

### Result

```json
{ "claim": "f3b1a2c4-…", "seq": 58, "final": true, "state": "partial",
  "tape": "ARCLTO8_117", "drive": "1",
  "destination": "/Volumes/NAS_A/FROM_TAPE/ARCLTO8_117",
  "counts": { "restored": 1, "unverified": 0, "skipped": 0, "failed": 1 },
  "bytes": 81234567890, "seconds": 412,
  "files": [
    { "path": "ProjetExemple/MASTER/film.mov", "state": "restored", "verified": "xxh128" },
    { "path": "ProjetExemple/MASTER/film.wav", "state": "failed", "code": "hash_mismatch",
      "message": "xxh64 91bc03de5f6a7b88 expected, 4c0d11aa9e3b2f60 read from the tape (twice)" } ],
  "filesTruncated": false }
```

- A file's `state`: `restored` (`verified` names the strongest hash that matched the request),
  `restored_unverified`, `skipped_identical`, `failed` with a `code`: `not_on_tape`,
  `not_a_file`, `size_mismatch`, `hash_mismatch`, `exists_different`, `read_error`,
  `write_error`, `no_space`, `cancelled`.
- Up to 2,000 files, every file is listed. Beyond, `counts` says everything and `files` lists only
  those that are not plainly `restored` (2,000 at most; `filesTruncated` says when there were more).
- `state`: `done` (every file restored or already there; look at `counts.unverified`), `partial`,
  `failed`, `cancelled`, `refused` (`code`: `no_restore_roots`, `destination_not_allowed`,
  `destination_missing`, `invalid_path`, `no_space`, `too_large`, `expired`).
- Answers as in § 5.

## 7. Eject jobs

```json
{ "id": "e77a…", "kind": "eject", "drive": "1", "tape": "ARCLTO8_090",
  "author": "Alex", "created": "2026-12-07T15:02:40Z", "expires": "2026-12-07T15:12:40Z" }
```

AlphaReplica ejects a tape **only on request** and only when all of this holds, looked at again
at that moment: no AlphaReplica job uses the drive, no other program has it mounted, and the tape
in it is the one named. Result `done`, or `refused` with `code` `in_use`, `busy`, `other_tape`,
`empty`, `blank` or `unsupported`. It goes through LTFS (the tape is mounted read-only with LTFS's
eject option, then unmounted: about a minute), so a blank or non-LTFS tape is ejected by hand.
The name is read from the tape first (one more read-only mount) unless AlphaReplica's own look
named it under two minutes ago; on the ejecting mount the name is checked again (LTFS's option
acts at unmount, so a different volume found there comes out all the same, and the result says so).
**`done` only when the drive, asked afterwards, says the cartridge is out of the reading
position** — in its mouth or taken out — **asked without a mount** (TEST UNIT READY, § 10: a mount
would load an ejected cartridge back in); a tape still loaded is `failed`, with the tape named in
`message`. After `done` the drive is reported `ejected` with that tape's name until the cartridge is
taken out (precision of 2026-12-07 and 2026-12-08: an eject returning is not a tape out). An eject
for a drive whose cartridge is already in its mouth is `done` only when it is the tape AlphaReplica
ejected there; for another name, or a cartridge ejected by hand (its name not known), `other_tape`.
A drive that does not answer TEST UNIT READY (§ 10) is `refused` with `busy` and the message « Drive N
does not answer: Mount it, then Eject »: the ejecting mount could load a cartridge left in its mouth
(Paul, 2026-12-08); a tape AlphaReplica itself has just had mounted (a restore's, an operator's mount)
is known to be loaded and is ejected all the same. A planner should give an eject a short `expires`. A planner offers an eject only when both hold:
the agent's last `sync` is under 120 s old (the age a restore asks for too, § 6), and that `sync`
reports the drive `idle` with that tape in it.

## 7b. Index jobs

Added 2026-12-07 (Paul): to bring a tape whole into the catalogues — a tape Canister wrote, one
whose catalogue was lost, one that comes back from elsewhere — without writing to it.

```json
{ "id": "1c9e…", "kind": "index", "drive": "1", "tape": "ARCLTO8_090",
  "hash": false, "eject": false,
  "author": "Alex", "created": "2026-12-07T15:05:00Z" }
```

- `drive` (required): a drive AlphaReplica listed, as a string, the `id` of `sync`'s `drives`
  (`"1"`). `tape` (optional): the name expected; the job is refused (`other_tape`) when the tape
  in the drive is another one. Like every job it carries `author` and `created`.
- A planner offers an index only when both hold: the agent's last `sync` is under 120 s old (the
  age a restore asks for too, § 6), and that `sync` reports the drive `idle` with that tape in it
  (not blank). AlphaReplica checks again in any case. `hash` (default false): read
  every file as well. `eject` (default false): eject the tape once indexed (LTFS's eject option, § 7).
- AlphaReplica **claims it only when that drive is available** (§ 10: no AlphaReplica job uses it,
  no other program has it mounted); until then it stays queued. It is looked at again when it
  starts, and refused with a `code`: `in_use` (an AlphaReplica job uses the drive), `busy`
  (another program has it mounted), `empty`, `blank` (no LTFS volume), `other_tape` (not the
  `tape` named), `invalid` (no such drive, or a malformed job).

What AlphaReplica does:

1. `mounting`: the tape is mounted **read-only** and its name read (§ 10 on what LTFS may still
   write; a write-protected tape is indexed the same way).
2. `indexing`: every file of the volume is listed from the mount — path, size, modification
   date — which reads only the LTFS index, no file (a few minutes for a full tape). Hidden files
   are listed (a session archives them); only the tape's own index, `AlphaReplica/<TAPE>.jsonl`
   (an item is never written at `AlphaReplica/` itself, § 5), and a `<name>.replica-partial` a
   stopped write left (§ 1) are left out. Links are neither followed
   nor listed. **A list is whole or it is not used**: a folder or file that cannot be read, or the
   mount going away (checked before and after the listing and the hashing), fails the job and
   records nothing.
3. `hashing` (with `hash: true`): every file is read, in the order it lies on the tape, for its
   `xxh64` and `xxh128`. A file that cannot be read is passed over (it stays listed, without new
   hashes) and named in the result's `unreadable`; the others are read. A full LTO-8 tape (12 TB
   at the drive's 300 MB/s or so) takes some
   11 hours: a planner should say so before offering it.
   Without `hash` (2026-12-16), the hashes the tape already carries are taken instead: every ASC MHL
   history (`ascmhl/`, as Hedge and AlphaReplica leave in each card folder) and every legacy `.mhl`
   (Canister, ShotPut) on the tape, read in tape order, give their hash to a listed file of the same
   size. A list that cannot be read is named in `unreadable`; the files stay listed. The same reading
   runs from the app (TAPE › Drive › *Read its contents*) and `replica tape index`.
4. The tape is recorded as **indexed by AlphaReplica**: its catalogue becomes exactly the files
   listed (a file the catalogue had that is no longer on the tape leaves it), `origin` is
   `replica`, `formatted` is kept as it was (an index is not a format), `updated` is now. A file
   whose size is unchanged keeps the hashes the catalogue had, unless this job read new ones.
   The export (§ 1) is written again at once.
5. The tape is unmounted (and ejected when `eject` is true).

Progress: phases `mounting`, `indexing`, `hashing`, then the result, with the fields of § 4:
`fraction` (the whole job), `filesDone` (files listed while `indexing`, files read while
`hashing`), `filesTotal`, `bytesDone` / `bytesTotal` (`hashing` only), `bytesPerSecond`,
`secondsLeft`, `currentFile`. **Cancellable** (§ 9): the list, once read, is recorded even if the
hashing is cancelled, with the hashes read so far. Only a final result is sent.

Result:

```json
{ "claim": "…", "seq": 9, "final": true, "state": "done",
  "tape": "ARCLTO8_090", "drive": "1",
  "files": 18234, "bytes": 11402331234567, "hashed": 0,
  "unreadable": [ { "path": "Film/b.mov", "why": "Input/output error" } ] }
```

`files` and `bytes` are what the tape holds now (the `.jsonl` of the export lists them), `hashed`
the files this job read, `unreadable` (absent when empty) the files it could not read. `state`:
`done`, `failed`, `cancelled` (with what was recorded), or
`refused` with the codes above.

## 8. When the planner cannot be reached

- A job that **has not started** waits: without a live lease nothing starts (§ 3).
- A job that **has started** goes on to its end. AlphaReplica keeps only its latest state (no
  backlog to replay) and the last 200 notes; the next `sync` that gets through says where it is.
- The **final result** is written to disk first, then sent, and sent again (after 5 s, then
  longer, up to every 5 minutes, across restarts) until the planner answers 200, or 404 / 409 /
  410, which close it: the planner no longer wants it, and AlphaReplica's own log keeps what was done.
- The catalogue export (§ 1) is written whatever the link does: a planner that reads it learns
  what is on the tapes even if a result never arrived.
- `sync` itself is retried after 5, 10, 20… up to 60 seconds; after a 429, when `Retry-After` says.
- AlphaReplica shows since when the planner has been silent; the planner shows since when
  AlphaReplica has (the last `sync`).

## 9. Cancelling

The planner lists the job in `stop` with `"reason": "cancelled"` (and answers 410 to a claim of it).

- **Not started**: the job is dropped; result `cancelled`.
- **A restore under way**: it stops at once; the file being read is discarded. Files already
  restored and verified stay and are reported.
- **A write under way**: it stops at once, like Stop in AlphaReplica. Items already read back and
  sealed are reported as sealed; the others are reported `cancelled`, with `onTape: "unverified"`
  when files of theirs sit on the tape. Nothing can be taken off a tape.
- An **index** stops at once: the file list, if it was read, is recorded with the hashes read so far.
- An **eject** is too short to cancel.

Cancelling is a request: until the result arrives, the planner shows the job as stopping.

## 10. Drives, and asking for a tape

A drive is **available** when no AlphaReplica job uses it and no other program has it mounted.
A job takes one drive (`single`, a `spread` batch, `restore`, `index`, `eject`) or two (`duplicate`), and a
drive runs one job at a time.

For each tape a job needs, in this order:

1. The tape is **already in an available drive**: it is used there. Available drives whose content
   is not known yet are looked at before going further (the tape may be in one of them). A drive
   reported `ejected` **with that very tape** counts: the job loads the cartridge back from the
   drive's mouth and identifies it as always (another volume found there is refused). A planner may
   therefore ask for a tape sitting ejected in a drive. The drive stays `ejected` until a mount has
   actually loaded the cartridge: a job that fails before (the drive taken meanwhile, a drive that
   does not answer) leaves it `ejected`, never loaded by a later look.
2. An available drive is **empty**, or holds an ejected cartridge of another tape: `waiting_for_tape`,
   `action: "insert"`, with that drive. A job for another tape (or a new one) never loads an ejected
   cartridge: the operator takes it out and inserts the tape asked for.
3. An available drive **holds another tape**: `action: "replace"`, with `holds` and `canEject`.
   AlphaReplica does not eject it on its own; the planner may offer an eject job (§ 7).
4. No drive is available: `waiting_for_drive`, with who holds each one.

- The drive in the message is a **proposal**: a named tape is found in whichever available drive
  it is put. Only a blank tape awaited under a new name is tied to its drive (§ 5): two jobs
  awaiting new tapes are proposed different drives, and a blank tape is the job's that was
  proposed its drive.
- A drive a job gives back is looked at again (the job may have formatted, erased or ejected its
  tape); a drive another program let go is looked at at once; a drive whose look failed (LTFS could
  not read it) is tried again once a minute, or when asked.
- **The tape decides what runs.** When two jobs wait, the drive goes to the one whose tape turns
  up; jobs for the same tape run in the order they were created, and the tape stays mounted
  between two restores.
- **Looks never load a cartridge** (2026-12-08). An LTO drive leaves an ejected cartridge in its
  mouth, and every LTFS mount loads such a cartridge back. So every automatic look first asks the
  drive with TEST UNIT READY through IOKit — empty, cartridge in the mouth, loaded — which loads
  nothing, and mounts (to read a name) only a loaded cartridge. It is not sent to a drive an
  AlphaReplica job uses or another program has mounted or is starting on, nor while a tape tool
  that may open any drive runs (ITDT and other firmware or diagnostic tools, an LTFS listing the
  drives): such a tool holds every drive (`busy`) while it runs, and a firmware update in
  AlphaReplica takes every drive first. Only an operator's action loads an ejected cartridge
  (Reload on the drive's card, `replica tape load`), or a job asking for that very tape; formatting
  refuses a cartridge in the mouth (« Reload it first »).
  **A drive that does not say is not ready** (2026-12-08, review): when the probe cannot open the
  drive (on macOS another process holding it looks like that), finds no such drive, or gets no
  answer, the drive is `unknown` with why, looked at again later, and nothing is mounted or loaded
  — never « cannot tell, so mount it ». A job (write or restore) for that drive waits and is tried
  again (every 15 s at most), never loads. The probe holds the drive open for the command only:
  milliseconds when the drive answers, 2 s per try at worst, one more try only after a unit
  attention. Each probe sent is written in the drive's probe log (`probe-drive<n>.log` beside the
  ltfs logs: return code, SCSI status, sense key/ASC/ASCQ, the state, milliseconds), and
  `replica tape probe --drive N | --all` sends one and prints the same.
- **Seeing a tape arrive.** Reading a tape's name means mounting it, which takes the drive tens of
  seconds. So while a job waits, AlphaReplica looks at its **empty** available drives every 15
  seconds (nothing is mounted to find a drive empty), and at a drive believed to hold another tape only when
  it ejected that tape itself, when `recheck` changes ("the tape is in", said at the planner), when
  the operator presses Check in AlphaReplica, and every 5 minutes.
- **Before any use the tape is identified again**: what a drive was last seen holding is never
  trusted to write or restore.
- A drive another program holds is never opened, not even to read a name: an `ltfs` mount, and
  from 0.3 an `mkltfs` or `ltfsck` at work, or a tape tool that may open any drive (all drives
  then), seen in the process list (`mkltfs` names its drive with
  `-d`/`--device`; `ltfsck` has no such option and takes the drive as its first operand,
  `ltfsck 1`). Who holds each drive is asked again at every look, without opening any.
  AlphaReplica unmounts only a tape it mounted itself, or a mount an AlphaReplica left behind when
  it quit or crashed (its `ltfs` then belongs to launchd); never an `ltfs` another living process
  started.

**Each mount may write.** Every mount of a tape, read-only or not, is a chance for LTFS to write an
index (below), and takes the drive tens of seconds: AlphaReplica mounts no more than it must. A
restore mounts once, and once more to eject after a verified success (§ 6); an eject mounts once
when a look named the tape under two minutes ago (else once more to read the name); reading a
name is one mount; finding a drive empty, or a cartridge in its mouth, is none.

**What "read-only" means here.** Restores (§ 6), indexes (§ 7b), ejects (§ 7) and the look that
reads a tape's name mount it with LTFS's `-o ro`: AlphaReplica writes no file on it. LTFS itself
may still write an index on the tape: at mount, when it finds the last index only in the data
partition (a session that ended without unmounting: it copies it to the index partition,
"Recovery", message 11022I) or repairs an inconsistent volume, and at unmount, when the current
index is not in the index partition (LTFS 2.4, `libltfs/ltfs.c`). That is LTFS completing what an
earlier session wrote, not new content, but it is a write. **Only the cartridge's write-protect
tab guarantees that nothing is written**: a tape from elsewhere, or one whose state is in doubt,
should be write-protected before it goes in; LTFS then mounts it read-only and still reads it.

## 11. Security

- **The token is the whole contract**: who holds it can queue any job. What that can make the
  archive machine do is bounded by AlphaReplica itself, whatever the planner says or has become:
  - read, onto tapes somebody inserted, folders inside *Archive only from*, after the operator's
    click unless he allowed otherwise;
  - write restored files under *Restore only into*, without replacing any file;
  - read a tape somebody inserted into its own catalogue (an index, read-only mount — see § 10 on
    what LTFS may still write);
  - eject an idle tape named exactly.

  It cannot erase or reformat a tape that holds a volume, write on a tape other than the one
  named, replace or delete a file, read or write outside the allow-lists and the mounted tape,
  touch a drive another program holds, change a setting, or run anything.
- **Token**: random, 32 bytes or more; the planner keeps only its hash and shows it once;
  AlphaReplica keeps it in the keychain, never in its preferences, exports, logs or reports.
  Replacing it at the planner ends the old one at once.
- **Transport**: § 2. Certificates are checked by the system; no redirect is followed; a call
  waits 20 seconds at most; an answer larger than its limit is dropped unread.
- **Paths** are outside input, each checked before a drive is touched and again once the tape is
  mounted: sources absolute, without `.`, `..` or control characters, inside the allowed folders;
  tape paths, `folder` and restore paths plain and relative; what they resolve to must stay inside
  the mounted tape or the allowed destination, links included. Tape names must be usable as one
  file name (no `/`, `\`, `:`, control character or leading dot). A `drive` must be one AlphaReplica
  listed. Nothing from a job is ever handed to a shell.
- **Allow-lists** (Settings › Tape): *Archive only from* (empty: any folder, for jobs the operator
  confirms; a job that starts without asking needs the list) and *Restore only into* (empty: no
  restore through the bridge). Both are reported in `sync` so the planner can warn early.
- **Text from the planner** (names, authors, messages) is shown as plain text, control characters
  made visible, never interpreted. A planner must treat what AlphaReplica sends (messages, file
  names, tape names) the same way.
- **Logs**: AlphaReplica logs a job's id, kind, tapes and counts, not whole bodies, and never the
  token or the `Authorization` header.
- **Limits.** AlphaReplica refuses what exceeds them, and never sends more.

| | Limit |
|---|---|
| `sync` request / answer | 64 KB / 256 KB; 8 drives, 20 jobs held, 50 jobs listed |
| A job (claim answer) | 4 MB; 500 items, 8 tapes, 2,000 files inline |
| A page of `files` | 4 MB, 5,000 files; 500,000 files per job |
| A result | 2 MB; 2,000 files listed |
| Strings | names and messages 500 characters, paths 4,096 bytes, tape names 200 characters |
| Pace | `sync` every 2 to 60 s; a planner should answer 429 beyond a few thousand calls an hour |

## 12. Version 1: compositions (AlphaReplica 0.2.x)

AlphaReplica polls the planner with a bearer token (kept in the keychain). The
planner's address must be `https://` (plain `http://` is accepted only for
`localhost` / `127.0.0.1` / `::1`), so the token and the compositions never cross
the network in clear.

### `GET {base}/api/replica/compositions`

Compositions ready to be written.

```json
{ "compositions": [ {
    "id": "41",
    "name": "Composition #41",
    "author": "Alex",
    "created": "2026-11-30T16:20:00Z",
    "generation": 8,
    "tape": "ARCLTO8_117",
    "items": [
      { "name": "Projet Exemple", "path": "/Volumes/RAID_A/PEX", "bytes": 6800000000000, "pathOnTape": "ProjetExemple" },
      { "name": "Second Projet",  "path": "/Volumes/NAS_A/SECOND", "bytes": 2400000000000 }
    ]
} ] }
```

- `path` is absolute **as seen from the archive machine**, without `.` or `..`.
  When the archive Mac lists folders under Settings (⌘,) › Tape › *Archive only from*,
  an item outside them is refused (an empty list accepts any folder).
- `tape` is optional: without it AlphaReplica plans (fills the loaded tape, then new ones).
- `pathOnTape` is optional (defaults to the folder name). It is a plain relative path:
  folder names separated by `/`, no leading `/`, no empty, `.` or `..` component, no
  control character, and not `AlphaReplica` itself (whatever the case: AlphaReplica keeps the tape's
  own index there; `AlphaReplica/something` is fine). It is checked again when the tape is mounted
  and must stay inside it, through no link that leads outside or nowhere.
- One invalid item refuses the whole composition; the operator sees each item's
  source folder and tape path before writing.
- An item is never split across tapes.

### `POST {base}/api/replica/compositions/{id}/archived`

Sent **once per composition**, when nothing more of it can happen in AlphaReplica: no job of it
runs or waits, and every item not archived has left the operator's list (removed by hand, or the
list replaced by another composition). An item that failed and is still listed may be written
again, so it holds the report: version 1 takes one report per composition (it closes it). A
composition written in several jobs (Spread, or one tape after another) is one report, with each
tape's items. `failed` lists the items no job archived (for a duplicate: not sealed on both tapes).

AlphaReplica keeps the report until the planner answers 2xx, and sends it again after a pause that
doubles from a minute up to half an hour, after a restart too. A refusal for good — 400, 404, 409,
410 or 422 — stops the retries: the report is kept, shown in the app's log as « refused by the
planner: <message> » (at once and at every launch), and not sent again unless the operator presses
*Send again* (TAPE › Reports not taken by Cockpit). 401 and 403 mean the token is wrong or expired:
the report waits, « not authorised — check the planner token in Settings », and is sent again once
the bridge's address or token changes, or at the next launch. A composition reported
(accepted or not) is never reported a second time, even when the operator uses it again. What each job of a composition
archived is kept on disk (`cockpit-compositions.json` beside the catalogue), so a composition used
again after a restart writes only what is not archived yet and reports the earlier items as
archived, not failed. Item names are unique within a composition (and within the operator's list):
a composition with two items of one name, or whose tape paths are the same or one inside the
other, is refused whole.

```json
{ "tapes": [ { "tape": "ARCLTO8_117", "items": ["Projet Exemple", "Second Projet"] } ],
  "failed": [] }
```

The planner then reads the new catalogue from the export (section 1) as usual.

### How the two versions live together

Version 1 has no claim, no progress and no cancellation; it stays for **one version**, so that a
planner and AlphaReplica need not be updated the same day.

- **A version 2 planner keeps both routes.** `GET compositions` lists its `write` jobs of mode
  `single` that are `queued` (the composition's `id` is the job's, `tape` its one tape if named);
  `spread`, `duplicate`, `restore` and `eject` jobs are never listed there (an old AlphaReplica
  would write a duplicate on one tape). `POST …/archived` is accepted for a job no version 2
  claim holds, and closes it as before; it is answered 409 when a claim holds the job.
- **AlphaReplica 0.3 speaks version 2 first.** If `sync` is answered 404 or 405 while
  `GET compositions` is answered 200, the planner is a version 1 one: AlphaReplica works as 0.2.x
  does (compositions listed in TAPE, started by the operator, `archived` at the end), and tries
  `sync` again every 10 minutes. If both answer 404, the address or the token is wrong.
- While `sync` answers, AlphaReplica never calls the version 1 routes.
- The version 1 routes and AlphaReplica's version 1 code go away one release after every
  AlphaReplica at a site runs 0.3.

## 13. Copies to disks, on the workstations

The same films often leave on several disks: one for the producer, one for a co-producer, one for a
fund. Most files are common, a few are not. The planner prepares those disks; AlphaReplica, on the Mac
where they are plugged in, reads each file once and writes it on every disk that takes it (COPY ›
From Cockpit).

This contract is apart from the tape one (§ 2 to § 12): several Macs speak it, not one, and its
**token is another one**, which opens these routes only. A workstation never sees the tape jobs.
Settings › General › *Copies from Cockpit*: address (`https://`) and token (keychain). Nothing of it
shows until an address is set.

All routes take `Authorization: Bearer <token>`. Without a valid one the planner answers a bare 404. A refusal about the copy itself carries `{"error": "…"}`: that is how AlphaReplica tells "no such copy" from "wrong token".

### `GET /api/replica/copies`

The copies with at least one disk nobody has taken; only those disks are listed, and only what they take.

```json
{ "copies": [ {
  "id": "…", "name": "Projet Exemple", "author": "Alex", "created": "2026-12-26T10:00:00Z",
  "source": { "server": "nas", "share": "WORK", "root": "PROJECTS" },
  "disks": [ { "id": "d1", "name": "HDD masters", "recipient": "Example Films", "labels": ["142"],
               "volumeUUID": "0B6F4C1E-…", "bytes": 640000000000 } ],
  "items": [
    { "kind": "file", "path": "FILM/MASTERS/H264/a.mov", "folder": "H264", "name": "a.mov", "bytes": 100, "disks": ["d1"] },
    { "kind": "folder", "path": "FILM/MASTERS/DCP/OV", "folder": "DCP", "name": "OV", "bytes": 100, "disks": ["d1"] },
    { "kind": "sequence", "path": "FILM/MASTERS/DCDM", "folder": "DCDM", "name": "FILM_20261226", "prefix": "FILM_20261226", "count": 24, "bytes": 500, "disks": ["d1"] }
  ] } ] }
```

- `path` starts from `source.root`. For a sequence it is the folder of its files: those named
  `prefix`, then `.` or `_`, a number or channel, and `.tif .tiff .dpx .exr .wav .aif .aiff`.
- `folder` is where the item goes on the disk (empty: at its top).
- `recipient`, `labels`, `volumeUUID`, `author` may be missing.

### `POST /api/replica/copies/<id>/claim`

`{ "claim": "…", "agent": {"name": "Mac 1"}, "disks": [{"id": "d1", "volume": "PRODUCTION", "volumeUUID": "…"}] }`

Sent when the operator presses Start, after everything was checked here. **A claim is per disk**: a
Mac may write two disks today and another Mac the third tomorrow. All the disks named, or none: 409 when
one is taken, 410 when one was withdrawn. The same claim sent twice is accepted twice.

### `POST …/progress`

`{ "claim": "…", "seq": 12, "disks": [{"id": "d1", "phase": "copying", "bytes": 1000}] }` → `{ "stop": ["d1"] }`

Every 5 s while it copies, every minute while it is stopped and may go on. `phase` is the engine's
(`scanning`, `copying`, `verifying`, `rereadingSource`, `healing`, `sealing`), `queued` or `paused`. An
older `seq` moves nothing back. `stop` names the disks the planner no longer wants: the batch stops, and
one with the other disks waits for Start.

### `POST …/result`

`{ "claim": "…", "disks": [{"id": "d1", "state": "sealed", "files": 12, "bytes": 1000, "message": ""}] }`

`sealed`: everything the disk takes is there and was read back; said as soon as it is true, so that the
disk can leave while another one is still written. `failed`: with the first reason; it may still become
`sealed` under the same claim. `stopped`: given back. Sent until accepted, across restarts; sending it
twice changes nothing. A `sealed` that arrives after a cancellation is accepted: the disk is done.

### What AlphaReplica does with it

- The disks become a batch of COPY (`CockpitCopy.batch`): one job per set of disks, then the files only
  one disk takes, each job after the ones that fill the same disk (`BatchJob.after`). The disk's top
  folder is the destination: one `ascmhl/` history for all it holds.
- A file whose size changed, or a sequence whose count changed, since the planner looked is refused before
  the disk is taken. A folder is copied as it is now.
- Nothing is ever replaced on a disk. A file of the same name and another size is said before Start.
- What was taken and what the planner was told is kept in `cockpit-copies.json` (`CockpitCopyLedger`).
  A disk whose volume UUID is not the one the copy began on is refused.

## Status

- Copies to disks (§ 13): implemented on both sides 2026-12-26; a first real copy was read back and sealed the same day.
- Catalogue export (§ 1): implemented (`CatalogExport`); Cockpit imports it since 2026-12-07.
  The precisions marked "from 0.3" (`formatted`, `origin`, `updated` at a session's end, stale
  `.jsonl` deleted, a tape described whole before an append) are implemented on `main` since
  2026-12-07 (`SPEC.md` § 3.8, step 1) and ship with 0.3; `erased.json`, NFC paths and the
  whole-or-nothing listing since the review of the same day; the NFC migration of an
  earlier catalogue, and an empty catalogue leaving `tapes.json` alone, since the second review;
  rows an AlphaReplica 0.2.8 still adds decomposed are merged too since the final review (the
  export then lists them in NFC, after the app or `replica` next opens the catalogue).
- Version 1 (§ 12): implemented on both sides (`ReplicaTape/CockpitBridge.swift`; Cockpit's two
  routes), in use since 2026-12-04.
- Version 2 (§ 2 to § 11): **designed, to do** on both sides (the `index` kind, § 7b, added
  2026-12-07; its catalogue side, `TapeIndexer` and `TapeCatalog.recordIndex`, is implemented and
  shared with the read of a tape before an append). Eight precisions agreed with Cockpit the same
  day are part of the contract: a `seq` kept across restarts and final results applied (§ 2),
  omitted rather than null (§ 2), every part of a write result naming its tape (§ 5), a job given
  back to a live claim (§ 3), `not_yours` (§ 2, § 4), when an index or an eject is offered (§ 7,
  § 7b), the claimed job's header (§ 3, § 6), a late result after a cancellation (§ 5); on
  AlphaReplica's side they are requirements on the client of `SPEC.md` § 3.8 step 8, not written
  yet. Still to check on real drives
  before it is fixed: LTFS's eject option, how long an empty and a loaded drive take to answer,
  and two drives writing at once (`SPEC.md` § 3.8, step 0).
- 2026-12-08 (`SPEC.md` § 3.8, verification review), implemented on AlphaReplica's side, simulated:
  a restore ejects only after a verified success (§ 6), the drive probe and « looks never load a
  cartridge » (§ 10), the `ejected` drive state and a job reloading the tape it asks for (§ 4,
  § 10), v1 reports sent until accepted (§ 12). The drive probe is not tried on a real drive yet;
  the `ejected` state goes out with the version 2 client (step 8). The same day's review of the
  probe: a drive that does not say is `unknown`, never mounted, and a job for it waits (§ 10, § 6);
  tape tools hold every drive (§ 10); an eject of another name on a cartridge already in the mouth
  is refused (§ 7); a v1 report refused for good is not retried, and none is sent twice (§ 12).
  Its second review: an eject on a drive that does not answer is refused (« Mount it, then Eject »,
  § 7), 401/403 wait for the token and a refused report can be sent again by hand (§ 12).
