#!/usr/bin/env bash
# Release AlphaReplica: what the app's updater reads (docs/releasing.md).
#
#   scripts/release.sh <version> --notes <notes.md> [--beta] [--publish]
#   scripts/release.sh <version> --notes <notes.md> [--beta] --discord-draft   # only the Discord draft
#
# Without --publish, everything happens on this Mac and nothing leaves it:
#   1. checks: on main, clean tree, the version is new and newer than the current one;
#   2. sets the version (Sources/ReplicaMHL/MHLModel.swift), builds and tests (swift test, --selftest);
#   3. NOTARIZE=1 scripts/make-app.sh: Developer ID, hardened runtime, notarized, stapled,
#      build/AlphaReplica-<version>.zip + .sha256;
#   4. checks the unzipped app against the exact requirement the updater enforces (identifier, this
#      team, Developer ID, notarized) and its version;
#   5. writes appcast.json (or appcast-beta.json with --beta) pointing at the release asset;
#   6. commits "AlphaReplica <version>" and tags v<version>.
# With --publish, then, in this order (the appcast goes live last, once its zip is downloadable):
#   7. pushes the tag to github and origin, creates the GitHub release with the zip and its SHA-256
#      (a pre-release with --beta), and checks the asset downloads;
#   8. pushes main to github (raw.githubusercontent.com serves the appcast from there) and origin;
#   9. writes the Discord announcement, build/discord-<version>.md (scripts/discord-draft.py: app and
#      version, 3-6 lines from the notes, the release URL, at most 1900 characters) and prints it with
#      the command that posts it. Nothing is posted: scripts/announce-discord.sh does, after asking.
# Publishing is a decision: run step 7-8 only when the release is wanted public; so is posting to Discord.
# --discord-draft writes step 9's draft alone (no check, build, commit or push), e.g. to redo it.
set -euo pipefail
cd "$(dirname "$0")/.."

REPO=cobaltfilms/AlphaReplica
VERSION="${1:-}"; shift || true
NOTES=""; BETA=0; PUBLISH=0; DRAFT_ONLY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --notes) NOTES="${2:-}"; shift 2 ;;
        --beta) BETA=1; shift ;;
        --publish) PUBLISH=1; shift ;;
        --discord-draft) DRAFT_ONLY=1; shift ;;
        *) echo "✗ unknown option $1" >&2; exit 2 ;;
    esac
done
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(b[0-9]+)?$ ]] || { echo "✗ version like 0.2.0 or 0.3.0b1, not '$VERSION'" >&2; exit 2; }
[[ -n "$NOTES" && -f "$NOTES" ]] || { echo "✗ --notes <file.md>: the release notes (Markdown), shown in the update window" >&2; exit 2; }
if [[ "$VERSION" == *b* && $BETA == 0 ]]; then echo "✗ $VERSION is a beta version: add --beta" >&2; exit 2; fi
APPCAST=appcast.json; [[ $BETA == 1 ]] && APPCAST=appcast-beta.json
TAG="v$VERSION"
DRAFTS="${DISCORD_DRAFT_DIR:-build}"   # where announce-discord.sh looks too
DRAFT="$DRAFTS/discord-$VERSION.md"

# The Discord announcement: written, shown, never posted from here.
discord_draft() {
    mkdir -p "$DRAFTS"
    local beta=(); [[ $BETA == 1 ]] && beta=(--beta)
    python3 -I scripts/discord-draft.py "$NOTES" "$DRAFT" "$VERSION" ${beta[@]+"${beta[@]}"}
    echo
    echo "----- $DRAFT -----"
    cat "$DRAFT"
    echo "-----"
    echo "To announce it (Paul's call; shows the draft and asks before posting):"
    echo "  scripts/announce-discord.sh $VERSION            # AlphaSUB's channel (Keychain item alphasub-discord-webhook)"
    echo "  scripts/announce-discord.sh $VERSION --dry-run  # the request body only, no Keychain, no network"
}
if [[ $DRAFT_ONLY == 1 ]]; then
    discord_draft
    exit 0
fi
ZIP="build/AlphaReplica-$VERSION.zip"
URL="https://github.com/$REPO/releases/download/$TAG/AlphaReplica-$VERSION.zip"

# ---- 1. checks -------------------------------------------------------------
[[ "$(git rev-parse --abbrev-ref HEAD)" == "main" ]] || { echo "✗ release from main" >&2; exit 1; }
if [[ -n "$(git status --porcelain)" ]]; then echo "✗ the working tree is not clean" >&2; git status --short >&2; exit 1; fi
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then echo "✗ tag $TAG exists already" >&2; exit 1; fi
CURRENT=$(sed -n 's/.*static let string = "\(.*\)".*/\1/p' Sources/ReplicaMHL/MHLModel.swift)
python3 -I - "$VERSION" "$CURRENT" <<'PY' || { echo "✗ $VERSION is not newer than the current $CURRENT" >&2; exit 1; }
import re, sys
def key(v):
    m = re.match(r'^(\d+)\.(\d+)\.(\d+)(?:b(\d+))?$', v)
    a, b, c, beta = m.groups()
    return (int(a), int(b), int(c), 1 if beta is None else 0, int(beta or 0))
sys.exit(0 if key(sys.argv[1]) > key(sys.argv[2]) else 1)
PY

# ---- 2. version, build, tests ----------------------------------------------
echo "==> AlphaReplica $CURRENT → $VERSION"
python3 -I - "$VERSION" Sources/ReplicaMHL/MHLModel.swift <<'PY'
import re, sys
v, path = sys.argv[1], sys.argv[2]
s = open(path).read()
s2, n = re.subn(r'static let string = "[^"]*"', f'static let string = "{v}"', s)
assert n == 1, "version line not found"
open(path, "w").write(s2)
PY
scripts/fetch-rclone.sh
swift build
swift test 2>&1 | tail -3
SELFTEST_LOG="build/selftest-$VERSION.log"
if ! .build/debug/AlphaReplica --selftest > "$SELFTEST_LOG" 2>&1; then
    grep -E '^✗|FAILED' "$SELFTEST_LOG" >&2 || tail -20 "$SELFTEST_LOG" >&2
    echo "✗ selftest failed: the whole log is in $SELFTEST_LOG" >&2; exit 1
fi
tail -1 "$SELFTEST_LOG"

# ---- 3. notarized app ------------------------------------------------------
NOTARIZE=1 scripts/make-app.sh
[[ -f "$ZIP" ]] || { echo "✗ $ZIP was not produced" >&2; exit 1; }

# ---- 4. the updater's own checks, on what will be downloaded ----------------
CHECK=$(mktemp -d -t alphareplica-release)
trap 'rm -rf "$CHECK"' EXIT
ditto -x -k "$ZIP" "$CHECK"
APP="$CHECK/AlphaReplica.app"
TEAM=$(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "✗ the app has no Team ID ($TEAM)" >&2; exit 1; }
REQ="anchor apple generic and identifier \"be.cobaltfilms.alphareplica\" and certificate leaf[subject.OU] = \"$TEAM\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and notarized"
codesign --verify --strict --deep --all-architectures -R "=$REQ" "$APP"
GOT=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
[[ "$GOT" == "$VERSION" ]] || { echo "✗ the app says $GOT, not $VERSION" >&2; exit 1; }
"$APP/Contents/MacOS/rclone" version >/dev/null
echo "✓ $ZIP: AlphaReplica $VERSION, team $TEAM, notarized — what the updater requires"

# ---- 5. appcast ------------------------------------------------------------
python3 -I - "$APPCAST" "$VERSION" "$URL" "$NOTES" <<'PY'
import json, sys
path, version, url, notes = sys.argv[1:5]
entry = {"version": version, "build": version, "notes": open(notes, encoding="utf-8").read().strip(),
         "url": url, "minimumSystemVersion": "14.0"}
with open(path, "w", encoding="utf-8") as f:
    json.dump(entry, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY

# ---- 6. commit and tag -----------------------------------------------------
git add Sources/ReplicaMHL/MHLModel.swift "$APPCAST"
git commit -q -m "AlphaReplica $VERSION"
git tag -a "$TAG" -m "AlphaReplica $VERSION"
echo "✓ committed and tagged $TAG (not published)"

if [[ $PUBLISH == 0 ]]; then
    cat <<EOF

Ready. To publish (the appcast goes live with the last push):
  git push github $TAG && git push origin $TAG
  gh release create $TAG $ZIP $ZIP.sha256 --repo $REPO --title "AlphaReplica $VERSION" --notes-file $NOTES$( [[ $BETA == 1 ]] && echo " --prerelease" )
  curl -fsIL $URL >/dev/null && echo asset ok
  git push github main && git push origin main
  scripts/release.sh $VERSION --notes $NOTES$( [[ $BETA == 1 ]] && echo " --beta" ) --discord-draft   # then the Discord draft
or run this script's steps 7-9 with --publish on a new version.
EOF
    exit 0
fi

# ---- 7. release asset first ------------------------------------------------
git push github "$TAG"
git push origin "$TAG"
PRE=(); [[ $BETA == 1 ]] && PRE=(--prerelease)
gh release create "$TAG" "$ZIP" "$ZIP.sha256" --repo "$REPO" --title "AlphaReplica $VERSION" --notes-file "$NOTES" ${PRE[@]+"${PRE[@]}"}
curl -fsIL "$URL" >/dev/null || { echo "✗ $URL does not download; main (and the appcast) not pushed" >&2; exit 1; }

# ---- 8. then the appcast ---------------------------------------------------
git push github main
git push origin main
echo "✓ published: $URL, $APPCAST live on github.com/$REPO"

# ---- 9. the Discord draft (not posted) --------------------------------------
discord_draft
