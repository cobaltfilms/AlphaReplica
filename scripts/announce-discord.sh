#!/usr/bin/env bash
# Post a release's Discord announcement (docs/releasing.md). Posting is Paul's call, each release.
#
#   scripts/announce-discord.sh <version> [--item <keychain service>] [--dry-run]
#
# Posts build/discord-<version>.md, the draft scripts/release.sh writes (--publish, or --discord-draft),
# to the Discord webhook kept in the login Keychain as a generic password: by default
# `alphasub-discord-webhook`, the channel AlphaSUB announces in; --item names another one.
#
#   - refuses when the draft is missing, empty or over Discord's 2000 characters;
#   - shows the draft and posts only after an interactive "y";
#   - the webhook never appears in an argument list or in the output: it is read with `security`,
#     handed to curl on its standard input as a config file (`curl --config -`), and the body is a
#     file built with python3 -I (json.dumps) with `allowed_mentions: {parse: []}`, so the message
#     pings no one (@everyone, @here, roles or users in the notes stay text);
#   - prints only the HTTP status (and, on an error, Discord's error message);
#   - --dry-run shows the request body and stops: no Keychain, no network.
set -euo pipefail
set +x
cd "$(dirname "$0")/.."

VERSION=""; ITEM=alphasub-discord-webhook; DRY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --item) ITEM="${2:-}"; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        -*) echo "✗ unknown option $1" >&2; exit 2 ;;
        *) [[ -z "$VERSION" ]] || { echo "✗ one version only" >&2; exit 2; }; VERSION="$1"; shift ;;
    esac
done
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(b[0-9]+)?$ ]] || { echo "usage: scripts/announce-discord.sh <version> [--item <keychain service>] [--dry-run]" >&2; exit 2; }
[[ "$ITEM" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "✗ --item: a Keychain service name such as alphasub-discord-webhook" >&2; exit 2; }

DRAFT="${DISCORD_DRAFT_DIR:-build}/discord-$VERSION.md"
[[ -f "$DRAFT" ]] || { echo "✗ no draft $DRAFT: write it with scripts/release.sh $VERSION --notes <notes.md> --discord-draft" >&2; exit 1; }

WORK=$(mktemp -d -t alphareplica-discord)
trap 'rm -rf "$WORK"' EXIT
BODY="$WORK/body.json"
# The body, and the draft's length in characters (what Discord counts), checked before anything else.
LENGTH=$(python3 -I - "$DRAFT" "$BODY" <<'PY'
import json, sys
draft, body = sys.argv[1:3]
text = open(draft, encoding="utf-8").read().strip()
with open(body, "w", encoding="utf-8") as f:
    json.dump({"content": text, "allowed_mentions": {"parse": []}}, f, ensure_ascii=False)
print(len(text))
PY
)
if (( LENGTH == 0 )); then echo "✗ $DRAFT is empty" >&2; exit 1; fi
if (( LENGTH > 2000 )); then echo "✗ $DRAFT is $LENGTH characters: Discord refuses over 2000. Shorten it." >&2; exit 1; fi

echo "----- $DRAFT ($LENGTH characters) -----"
cat "$DRAFT"
echo "-----"

if [[ $DRY == 1 ]]; then
    echo "Dry run: the request body (POST, Content-Type: application/json). Nothing read from the Keychain, nothing sent."
    python3 -I -m json.tool --no-ensure-ascii "$BODY"
    exit 0
fi

[[ -t 0 ]] || { echo "✗ not posting without someone at the terminal to answer" >&2; exit 1; }
read -r -p "Post this to Discord (Keychain item $ITEM)? Type y to post: " ANSWER
[[ "$ANSWER" == "y" || "$ANSWER" == "Y" ]] || { echo "Not posted."; exit 1; }

WEBHOOK=$(security find-generic-password -s "$ITEM" -w 2>/dev/null) || { echo "✗ no Keychain item '$ITEM' (generic password holding the webhook URL)" >&2; exit 1; }
# A Discord webhook and nothing else: no other host, no quote or space that could change curl's config.
if ! [[ "$WEBHOOK" =~ ^https://((ptb|canary)\.)?discord(app)?\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]]; then
    unset WEBHOOK
    echo "✗ Keychain item '$ITEM' does not hold a Discord webhook URL (not shown)" >&2
    exit 1
fi

RESPONSE="$WORK/response.json"
set +e
# printf is a shell builtin: the URL goes to curl's standard input, never into an argument list.
STATUS=$(printf 'url = "%s"\n' "$WEBHOOK" | curl --config - --silent --proto '=https' --max-time 30 \
    --request POST --header 'Content-Type: application/json' --header 'User-Agent: AlphaReplica-release' \
    --data-binary "@$BODY" --output "$RESPONSE" --write-out '%{http_code}' 2>/dev/null)
CURL=$?
set -e
unset WEBHOOK

if [[ $CURL != 0 ]]; then
    echo "✗ the request did not complete (curl exit $CURL); nothing is known to be posted" >&2
    exit 1
fi
if [[ "$STATUS" == 2* ]]; then
    echo "HTTP $STATUS: posted"
    exit 0
fi
MESSAGE=$(python3 -I - "$RESPONSE" <<'PY' 2>/dev/null || true
import json, sys
try:
    r = json.load(open(sys.argv[1], encoding="utf-8"))
    print(f'{r.get("message", "")} (code {r.get("code", "?")})' if isinstance(r, dict) else "")
except Exception:
    print("")
PY
)
echo "✗ HTTP $STATUS${MESSAGE:+: $MESSAGE}" >&2
exit 1
