#!/usr/bin/env python3
"""Write the Discord announcement of a release from its notes file (docs/releasing.md).

    scripts/discord-draft.py <notes.md> <out.md> <version> [--beta]

The announcement is short: the app and version, 3 to 6 lines condensed from the notes (their
top-level bullets, or their sentences when there are too few), and the GitHub release URL. It is
checked to stay within 1900 characters (Discord refuses a message over 2000). Nothing is posted:
scripts/announce-discord.sh does that, after asking.
"""
import re
import sys

LIMIT = 1900
REPO = "cobaltfilms/AlphaReplica"
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(b[0-9]+)?$")


def plain(s):
    """One line of Discord Markdown: links as their text, no URL (the release link is the only one)."""
    s = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", s)
    s = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", s)
    s = re.sub(r"<?https?://[^\s>]+>?", "", s)
    s = re.sub(r"\s+", " ", s).strip()
    return s.rstrip(" :;,")


def shorten(s, n):
    if len(s) <= n:
        return s
    # Whole sentences first: a line that ends where a sentence does reads better than one cut mid-way.
    kept = ""
    for sentence in re.split(r"(?<=[.!?])\s+(?=[A-Z`*(])", s):
        if len(kept) + len(sentence) + 1 > n:
            break
        kept = (kept + " " + sentence).strip()
    if kept and kept.count("**") % 2 == 0 and kept.count("`") % 2 == 0:
        return kept
    cut = s[: n - 1].rsplit(" ", 1)[0].rstrip(" ,;:.")
    # An emphasis or code span cut in half would show its markers: drop them.
    return re.sub(r"[*_`]+", "", cut) + "…"


def items_from(text):
    bullets, paragraphs, para = [], [], []
    last_was_bullet = False

    def flush():
        if para:
            paragraphs.append(" ".join(para))
            para.clear()

    for line in text.splitlines():
        t = line.strip()
        indent = len(line) - len(line.lstrip())
        m = re.match(r"^(?:[-*+]|\d+[.)])\s+(.*)$", t)
        if m and indent < 2:
            flush()
            bullets.append(m.group(1))
            last_was_bullet = True
        elif m:
            continue  # a nested bullet: detail, left out
        elif not t or t.startswith("#") or re.fullmatch(r"[-*_]{3,}", t):
            flush()
            last_was_bullet = False
        elif last_was_bullet and indent > 0:
            bullets[-1] += " " + t  # a bullet's wrapped line
        else:
            para.append(t)
            last_was_bullet = False
    flush()

    items = [plain(b) for b in bullets]
    if len(items) < 3:
        for p in paragraphs:
            for sentence in re.split(r"(?<=[.!?])\s+(?=[A-Z`*(])", p):
                if len(items) >= 6:
                    break
                items.append(plain(sentence))
    return [i for i in items if i][:6]


def compose(version, beta, items, width):
    url = f"https://github.com/{REPO}/releases/tag/v{version}"
    head = f"**AlphaReplica {version}**" + (" (beta)" if beta else "") + " is out."
    where = ("On the beta channel (Settings › Updates): AlphaReplica › Check for Updates…, or download: "
             if beta else "AlphaReplica › Check for Updates…, or download: ")
    lines = [head, ""] + [f"- {shorten(i, width)}" for i in items] + ["", where + url]
    return "\n".join(lines) + "\n"


def main(argv):
    args = [a for a in argv if a != "--beta"]
    if len(args) != 3:
        print("usage: discord-draft.py <notes.md> <out.md> <version> [--beta]", file=sys.stderr)
        return 2
    notes, out, version = args
    if not VERSION_RE.match(version):
        print(f"✗ version like 0.2.0 or 0.3.0b1, not '{version}'", file=sys.stderr)
        return 2
    beta = "--beta" in argv or "b" in version
    with open(notes, encoding="utf-8") as f:
        items = items_from(f.read())
    if not items:
        items = ["See what changed in the release notes."]
    if len(items) < 3:
        print(f"! only {len(items)} line(s) found in the notes: edit {out} before posting", file=sys.stderr)

    width = 200
    text = compose(version, beta, items, width)
    while len(text) > LIMIT and len(items) > 3:
        items = items[:-1]
        text = compose(version, beta, items, width)
    while len(text) > LIMIT and width > 60:
        width -= 20
        text = compose(version, beta, items, width)
    if len(text) > LIMIT:
        print(f"✗ the announcement is {len(text)} characters, over {LIMIT}", file=sys.stderr)
        return 1
    with open(out, "w", encoding="utf-8") as f:
        f.write(text)
    print(f"✓ {out}: {len(text)} characters (limit {LIMIT}; Discord refuses over 2000)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
