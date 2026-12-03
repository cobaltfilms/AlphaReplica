# AlphaReplica ↔ planning tools (Cockpit) — the tape bridge

Optional. AlphaReplica works without it; with it, a planning tool decides *what*
goes on tape and AlphaReplica writes, verifies and catalogues it.

Two rules shape it:

- **AlphaReplica pulls, the planner never writes on the archive machine.**
  Cockpit keeps its "read-only on the archive Mac" rule.
- **Open formats only.** Everything here is plain JSON/JSONL and ASC MHL, so any
  MAM or script can use it, not just Cockpit.

## 1. Catalogue export (AlphaReplica → anyone)

`replica catalog export <folder>` (and the app, after every tape session) writes:

```
<folder>/tapes.json              [{name, generation, capacity, used, fileCount, origin, location, updated}]
<folder>/tapes/<TAPE>.jsonl      one line per file:
                                 {"tape","path","size","mtime","xxh64","xxh128"}
```

- `path` is relative to the tape root, `/`-separated.
- `origin` is `replica` (written by AlphaReplica) or `canister` (imported).
- `xxh64` is always present for tapes AlphaReplica writes (what Canister-era tools and
  Cockpit's importer read); `xxh128` too. Canister imports carry `xxh64` only.
- The same JSONL is written **on the tape itself** at `AlphaReplica/<TAPE>.jsonl`.

Default export folder on the archive Mac:
`~/Library/Application Support/AlphaReplica/Export/`. Cockpit reads it over SSH,
like it reads Canister's `Catalogs/` and `Media Hash Lists/` today
(`src/lib/canisterSync.ts` → a sibling `replicaSync.ts`).

`replica tapes --json` replaces `open canister://gettapes?path=…; sleep 4; cat …`:
it answers synchronously with the drives and the preflight checks.

## 2. Compositions (planner → AlphaReplica)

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
  control character. It is checked again when the tape is mounted and must stay inside it.
- One invalid item refuses the whole composition; the operator sees each item's
  source folder and tape path before writing.
- An item is never split across tapes.

### `POST {base}/api/replica/compositions/{id}/archived`

Sent once the session ends.

```json
{ "tapes": [ { "tape": "ARCLTO8_117", "items": ["Projet Exemple", "Second Projet"] } ],
  "failed": [] }
```

The planner then reads the new catalogue from the export (section 1) as usual.

## Status

- AlphaReplica side: implemented (`ReplicaTape/CockpitBridge.swift`, `CatalogExport`).
- Cockpit side: **to do** — the two endpoints above and `replicaSync.ts`.
