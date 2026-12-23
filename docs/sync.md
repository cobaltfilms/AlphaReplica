# SYNC: two folders kept the same

What only one side has goes to the other. Made also for two libraries that were kept by hand and drifted
apart, where the same thing is no longer called the same on both sides. In the app: the SYNC workspace.
On the command line: `replica sync`. Both use the same engine and the same saved syncs.

```bash
replica sync /Volumes/LIBRARY /Volumes/BACKUP --report ~/plan.tsv    # compares, writes nothing on either side
replica sync /Volumes/LIBRARY /Volumes/BACKUP --apply                # does it
```

The first folder is A, the second B.

## In the app

- **New sync…**, or drop two folders. **Compare** only reads. The plan lists what would be done, line by line;
  the button in the middle changes what is done with a line, or with a whole folder. **Sync** carries it out.
  While it compares, it shows the folder being listed on each side and the files found so far: a folder that
  takes hours (a media server's library, a system backup) shows, and can be left out in Filter.
- What only a person can tell is under **To decide** and is left out until decided.
- **Rules**: direction (two ways, one way, mirror), folder structure, what happens to changes.
  **Filter**: patterns to leave out, rules on name, folder, extension, size, dates, tag, permissions; filters
  can be saved under a name. **When**: times, a drive or share that appears, files that change, the app
  opening. **Safety**: archive, copies, periodic check.
- Schedules run while AlphaReplica is open, its window closed or not (Settings › General › In the background).
  The Mac is kept awake during a sync. Waking it for one needs an administrator: When gives the command.
- Notifications: this Mac, ntfy, webhook, e-mail through your own SMTP server (Settings › Notifications).

## Deciding many lines at once

Tick lines, a folder, or with the box above the list all that is shown, then **Set all to…** gives them one choice
(Skip, Keep A…). **Copies to A**, **Copies to B** and **Find** narrow what is shown; Find takes several names, apart by
semicolons: `Salt Harbour; Low Tide`.

## Folder structure

| | |
|---|---|
| Leave each side as it is | new files go into the folder that corresponds, whatever its name |
| Reproduce the folders of A (or B) | the other side is rearranged: same folders, empty ones too. Files are moved there, not copied again |
| …and the same names | files take the names they have on that side too |

## What is replaced or removed

- A **saved** sync remembers what both sides held. So it can tell a file removed on one side from one that was
  never copied, and which side a file changed on. The first time, and with two bare folders on the command
  line, nothing is known: a file on one side only is copied, two versions of one file are a question.
- Changed on one side: the newer one replaces the other. Changed on both, or removed on one: asked, unless
  Rules say otherwise. **Mirror** replaces and removes whatever differs from the side it mirrors.
- Nothing replaced or removed is deleted at once: it moves to `.alphareplica-archive`, hidden at the top of its
  side, and can be put back (Archive). At the end of a sync, what is beyond 5 versions of a file or 90 days is
  deleted for good (Safety).
- By itself, a sync leaves questions out, and does nothing at all if it would remove more than 50 files
  (When). A side that is not there, or suddenly empty, is refused, not taken for removals.

## How it recognises what is written differently

In this order:

1. **Same path** (letter case and Unicode form aside) and same size: the same file.
2. **Same contents.** Files of one size are read: whole up to 3 MB, else 1 MB at the start, middle and end.
   Equal means the same file, whatever its name or folder; it is not copied. Below 1 MB (covers, sidecars)
   that counts only between folders that correspond, since unrelated folders often hold the same small file.
3. **Which folder is which.** The files two folders share say that `Show` is `Show (2013)`, or that
   `Show/Season 1` is kept flat in `Show`. A new episode then goes into the folder that exists there.
4. **Same name written differently**: case, accents, punctuation, dashes, spaces, invisible characters
   (`5 %` and `5%`, `A – B` and `A - B`).
   Mac OS Extended (HFS+) takes two names that differ only by a joiner, a direction mark or a zero-width no-break
   space for one. Two such files with the same contents on the other volume: it has it once, nothing is copied. With
   other contents, the plan asks.
5. **Names that only look alike**, with nothing in common to prove it: a letter or two in a long word
   (`popolo` / `populo`), a year on one side only, years one apart. Nothing is copied; the plan lists them
   to decide. `--copy-similar` copies them. Episodes, languages, resolutions and part numbers are never
   taken for typing mistakes.

A file that cannot be read to be compared is listed, not copied. A folder that cannot be listed stops the
whole comparison: what it holds would look missing.

## Options

| Option | |
|---|---|
| `--apply` | do it |
| `--only a-to-b` / `b-to-a` | copy one way only |
| `--mirror a` / `b` | make the other side the same as this one: replaces and removes there too, through the archive |
| `--folders-from a` / `b` | arrange the other side's folders as on this side, empty ones too, before copying. A name already taken is left as it is |
| `--names-from a` / `b` | the same, and the files' names too |
| `--two-versions ask` / `newer` / `a` / `b` | one path, two contents: which one wins (default: neither) |
| `--copy-similar` | copy what only looks like something on the other side |
| `--ignore PATTERN` | leave out a name (`*.db`) or a path from the top (`System_Backups`); repeatable |
| `--checksum` | read files whole, those at the same path too |
| `--report FILE` | every line of the plan, as TSV (columns `action`, `a`, `b`, `sizeA`, `sizeB`, `why`) |
| `--parallel N` | files copied at once (default 4) |
| `--json`, `--progress`, `--plan` | for scripts, see below |

`.DS_Store`, `._*`, `Icon` files and the volumes' own folders are always left out; symbolic links too.

## In a script

Compare, read the plan, carry out what was agreed:

```bash
replica sync /Volumes/LIBRARY /Volumes/BACKUP --json > plan.json      # writes nothing on either side
jq '.items |= map(select(.a // "" | startswith("Private/") | not))' plan.json > agreed.json
replica sync --plan agreed.json --json                                # checks the file, does nothing
replica sync --plan agreed.json --apply --json --progress             # does those lines, no others
```

`-` reads the plan from the standard input. `replica sync schema` prints its JSON Schema. One command does
it all without a review: `replica sync A B --apply --json`.

| `action` | Carried out | Says |
|---|---|---|
| `copy-a-to-b`, `copy-b-to-a` | yes | the other side's path is where the file goes |
| `rename-on-a`, `rename-on-b` | yes | the file on that side takes the other side's path |
| `named-differently` | no | the same file, under two names or in two folders |
| `second-copy` | no | the other side has it once |
| `replace-on-a`, `replace-on-b` | yes | the other side's file takes its place; the old one goes to the archive |
| `remove-on-a`, `remove-on-b` | yes | to the archive |
| `folder-on-a`, `folder-on-b` | yes | a folder is made there |
| `empty-folder-on-a`, `empty-folder-on-b` | yes | a folder is taken away, if empty by then |
| `gone-from-a`, `gone-from-b` | no | removed there since the last sync: to decide |
| `two-versions` | no | one name, different contents |
| `to-check` | no | looks alike, or could not be read (`why`) |

- To settle a line, change its `action`; if the name is taken, also the path it goes to. To keep both
  versions: `"action": "copy-a-to-b"`, `"b": "film (A).mov"`.
- The plan is read strictly: an unknown key or action, a path that leaves its folder or two files going to
  one place are refused, all said at once, and nothing is done.
- A file whose size or date (`modified`) changed since the plan fails; the others go on.
- A plan stopped half way can be given again: what is at its place with its size counts in `alreadyDone`.
- With `--json`, stdout is one JSON document, errors included
  (`{"error": …, "problems": [{"item", "message"}]}`). With `--apply` it holds `result`: `renamed`, `copied`,
  `replaced`, `removed`, `purged`, `bytes`, `alreadyDone`, `stopped`, `failures[]` (`side`, `path`, `detail`).
- `--progress`: a line like `{"bytes":…,"totalBytes":…,"files":…,"totalFiles":…}` on stderr every 2 s.

### Saved syncs

```bash
replica sync save Library /Volumes/LIBRARY /Volumes/BACKUP --folders-from a --ignore "*.db"
replica sync run Library --apply --json          # what needs a decision is left out, counted in the plan
replica sync check Library                       # reads both sides whole; status 1 if not the same
replica sync archive Library --find .srt         # what was replaced or removed, with its id
replica sync restore Library <id> --to other     # original (default), other, or a folder
replica sync list | show Library | forget Library
```

`show` prints every setting as JSON (rules, filter, schedule, archive, before and after scripts); change it and
give it back with `replica sync save --task task.json`. An unknown key is refused. They are the syncs of the app,
in `~/Library/Application Support/AlphaReplica/syncs`; a change made on one side shows on the other. Two runs of one
sync at once are refused.

### Leaving a plan in the app

`replica sync --plan … --apply` does it at once. To have somebody look first, leave the plan in the app:

```bash
replica sync propose Library agreed.json --note "Older versions, better ones exist" --json
replica sync proposal Library --json     # {"waiting": true, "lines": 44, "lastRun": …}
replica sync withdraw Library            # takes it away; no file is touched
```

It shows in SYNC, on that sync, with its note, and each line's `why` under the line. The person changes or skips
lines, then presses **Sync**: only those lines are done, nothing else is compared or copied. **Discard** takes the
plan away. Nothing is ever done without them; what is removed or replaced goes to the archive, as always.

- Every file of the plan must be there with its size (and `modified`, if given), and no line may write on a side
  that the sync only reads. Else it is refused whole, exit status 2, every problem said by its place in `items`.
- One plan waits per sync: a new one takes its place. It waits as long as needed, also when the app is not open,
  and beside a comparison on screen. The sync's own schedule does not carry it out.
- A file that changed since then is not touched. After a stop or a failure the plan stays, and Sync does what is left.
- `proposal` says `"waiting": false` once it is done or discarded; `lastRun` says what the last run did.

The programs set in When › Script get `REPLICA_SYNC` (its name), `REPLICA_SYNC_ID`, `REPLICA_SYNC_A`, `REPLICA_SYNC_B`;
the one after also `REPLICA_SYNC_COPIED`, `_REPLACED`, `_REMOVED`, `_MOVED`, `_FAILED`, `_TO_DECIDE`.

Exit status: 0 compared or done · 1 a file failed · 2 refused, nothing was done · 4 stopped (Ctrl-C, SIGTERM).

## The copies

Each file is written under a temporary name, flushed to the medium, read back and compared (xxh128), dated
like the original, and only then given its name, by a rename that refuses to replace. A share that drops its
session is tried again. A file that changed since the comparison is refused. Stop with Ctrl-C and run the
command again: what is done is recognised. No MHL is written: `replica copy` is the tool for a sealed copy.

## Network shares

macOS is slow to list the folders of an SMB share: some 100 a second on the share this was measured on, one at a
time, and only 9 a second when eight were asked for at once. So the folders of a share are listed one by one.
Asking about a file whose path is known went over thirty times faster. So a **saved** sync remembers what each folder of a share held:

- The first comparison lists everything. The next ones list only the folders whose date changed; every file
  is still asked its size and date.
- A comparison that is stopped, or cut off, keeps what it listed.
- Folders are listed again every one to two weeks whatever their date, and by **Check both sides** and **Read files
  whole**. A server found not to date its folders is always listed in full.
- Leave out what is not to be kept the same (a media server's library, system backups): it can hold more
  folders than all the rest.

The disks of this Mac need none of this, nor do two bare folders on the command line use it.

## Limits

- No frozen copy (snapshot) of the source: a file that changes while it is copied fails and is taken next time.
- A change of tags or permissions alone is not noticed; they are copied with the file. A folder's own tags are not.
- On a network share, "files change" sees what this Mac changes there; use a time for the rest.
- No bootable backup of a system, and no agent on another machine: mount its disk or share.
