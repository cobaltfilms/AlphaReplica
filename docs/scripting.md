# Scripting AlphaReplica (scripts and AI agents)

`replica batch` prepares copies **in the app** from a JSON file. The batch appears under COPY, checked
and ready; the operator presses **Start**, or the script runs `replica batch start`. The copies are
COPY's own: read back, sealed with an ASC MHL, with a certificate and a HISTORY entry.

The tool is inside the app: `/Applications/AlphaReplica.app/Contents/MacOS/replica`. To have it in the
path: `ln -s /Applications/AlphaReplica.app/Contents/MacOS/replica /usr/local/bin/replica`.

## In four commands

```bash
replica batch schema                          # every key of the file, as a JSON Schema
replica batch check day04.json --json         # problems, files, bytes, free space; changes nothing
replica batch add day04.json --json           # prepared in the app; the answer holds its "id"
replica batch start <id> --wait --timeout 90 --json   # or leave Start to the operator
```

`-` instead of a file reads the standard input. `add --start` does both. `status <id> --wait` also waits
for an operator to press Start. `stop`, `remove`, `list`: see `replica batch help`.

## The file

```json
{
  "version": 1,
  "name": "PEX DAY04",
  "note": "Shown to the operator",
  "defaults": { "to": ["/Volumes/RAID/PEX/DAY04", "/Volumes/SHUTTLE/PEX/DAY04"], "hash": ["xxh128", "md5"] },
  "jobs": [
    { "id": "cam-a", "from": "/Volumes/A012", "label": "A012" },
    { "id": "luts", "from": "/Volumes/RAID/PEX/LUTS", "include": ["show.cube", "CDL"], "to": "/Volumes/SHUTTLE/PEX" }
  ]
}
```

- Each job copies the folder `from` to `<to>/<label>` in every `to`. To copy single files, give their
  folder and list them in `include`.
- `defaults` holds options for every job; a key given in a job replaces it (lists are not merged).
- `hash`, `verify` and `rereadSource` left out follow COPY's settings in the app.
- Read strictly: an unknown key, a relative path or a wrong type is refused, and every problem is given at once.
- A job cannot read what another job of the same batch writes: make two batches.
- Clouds, tapes, folder templates and ARRIRAW → HDE are not in batches. `replica copy --cloud` and
  `replica tape write` do the first two, outside the app.

## Reading the answer

With `--json`, stdout is one JSON document, errors included (`{"error": …, "problems": [{"job", "field", "message"}]}`).

| Key of a status | Says |
|---|---|
| `state` | `prepared` · `checking` · `running` · `done` · `failed` · `stopped` · `interrupted` (the app quit) · `removed` |
| `sealed`, `jobs[].sealed` | every copy read back and matched: **the only proof that a copy is good** |
| `jobs[].destinations[]` | `state` (`sealed`, `copied`: sizes only, `failed`), `mhl`, `failures` |
| `jobs[].percent`, `phase`, `bytesPerSecond` | where a running copy is, in the phase going on |
| `jobs[].sourceFailing` | the source read differently twice: do not reuse it |
| `problems` | why it did not start, the last time it was asked to |

Exit status: 0 done as asked · 1 failed · 2 the command or the batch is wrong, nothing was done. With
`--wait`: 0 done · 1 a copy failed or could not start · 4 stopped, interrupted or removed · 5 not over
yet (after `--timeout`): ask `status` again.

`failed`, `stopped` and `interrupted` batches go on with `start`: what is copied and verified is not done again.

## What a script can and cannot do

- A batch never replaces a different file, never deletes, never ejects or formats anything.
- A batch is checked again when it is started: a card pulled out or a full drive is said, and nothing starts.
- After the app is quit, an unfinished batch is listed again at the next launch. It never starts by itself.
- No server, no port: the tool and the app meet in `~/Library/Application Support/AlphaReplica/batches`.
  Whoever can write there can prepare and start copies, with the rights of this user, as they could with `replica copy`.

## Two-way copies

`replica sync` keeps two folders the same. The syncs of the app's SYNC run from a script too (`replica sync run NAME --apply`). Its plan is a JSON file a script can
read, change and give back (`--json`, `--plan`, `replica sync schema`): see [sync.md](sync.md), "In a script".
`replica sync propose NAME plan.json` leaves it in the app instead, as `batch add` does for COPY: somebody looks at it there and presses Sync.
