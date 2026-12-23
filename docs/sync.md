# Two-way copy: `replica sync`

Completes two folders from each other: what only one side has goes to the other. Made for two libraries
that were kept by hand and drifted apart, where the same thing is no longer called the same on both sides.

```bash
replica sync /Volumes/LIBRARY /Volumes/BACKUP --report ~/plan.tsv    # compares, writes nothing on either side
replica sync /Volumes/LIBRARY /Volumes/BACKUP --apply                # does it
```

The first folder is A, the second B. Read the plan before `--apply`.

## What it never does

- **Delete.** A file you removed from one side on purpose comes back from the other: it cannot tell
  "removed" from "never copied". Use `--only a-to-b`, or leave the folder out with `--ignore`.
- **Replace.** Two versions of one file are listed, and neither is copied.
- **Write without `--apply`.** Comparing only reads.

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
| `--names-from a` / `b` | also rename the other side's files as on this side, before copying. Folders left empty by it are removed; a name already taken is left as it is |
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
  `bytes`, `alreadyDone`, `stopped`, `failures[]` (`side`, `path`, `detail`).
- `--progress`: a line like `{"bytes":…,"totalBytes":…,"files":…,"totalFiles":…}` on stderr every 2 s.

Exit status: 0 compared or done · 1 a file failed · 2 refused, nothing was done · 4 stopped (Ctrl-C, SIGTERM).

## The copies

Each file is written under a temporary name, flushed to the medium, read back and compared (xxh128), dated
like the original, and only then given its name, by a rename that refuses to replace. A share that drops its
session is tried again. A file that changed since the comparison is refused. Stop with Ctrl-C and run the
command again: what is done is recognised. No MHL is written: `replica copy` is the tool for a sealed copy.
